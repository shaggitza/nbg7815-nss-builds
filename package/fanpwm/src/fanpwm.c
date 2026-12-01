/*
 * fanpwm - software PWM fan controller for ZyXEL NBG7815 (OpenWrt)
 *
 * The board exposes the fan power enable on a single GPIO exported through
 * the gpio-export driver as /sys/class/gpio/fan/value. The kernel has no PWM
 * controller for it, so we bit-bang a duty cycle from userspace.
 *
 * Duty cycle follows the hottest sensor with an exponential moving average,
 * so the fan runs slow (and quiet) when the box is cool and ramps up under
 * load. On SIGTERM/SIGINT the fan is left at 100% as a fail-safe.
 *
 * The PWM is paced with absolute CLOCK_MONOTONIC deadlines so the average
 * period stays correct even when a wakeup overshoots.
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define GPIO_PATH "/sys/class/gpio/fan/value"
#define STAT_PATH "/tmp/fanpwm.stat"

static volatile sig_atomic_t stop_flag = 0;
static int gpio_fd = -1;

static const char *temp_files[] = {
	"/sys/class/thermal/thermal_zone0/temp",  /* nss-top */
	"/sys/class/thermal/thermal_zone9/temp",  /* cluster */
	"/sys/class/thermal/thermal_zone5/temp",  /* cpu0 */
	"/sys/class/thermal/thermal_zone13/temp", /* board (tmp103) */
};

static int temp_milli(const char *path)
{
	char buf[32];
	int fd, n;
	long v;

	fd = open(path, O_RDONLY);
	if (fd < 0)
		return -1;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0)
		return -1;
	buf[n] = 0;
	v = strtol(buf, NULL, 10);
	if (v <= 0 || v > 200000)
		return -1;
	return (int)v;
}

static int hottest_temp(void)
{
	int i, t, max = -1;

	for (i = 0; i < (int)(sizeof(temp_files) / sizeof(temp_files[0])); i++) {
		t = temp_milli(temp_files[i]);
		if (t > max)
			max = t;
	}
	return max;
}

static void set_fan(int v)
{
	if (gpio_fd < 0)
		return;
	if (lseek(gpio_fd, 0, SEEK_SET) != 0) {
		close(gpio_fd);
		gpio_fd = open(GPIO_PATH, O_WRONLY);
		if (gpio_fd < 0)
			return;
	}
	if (write(gpio_fd, v ? "1" : "0", 1) != 1) {
		close(gpio_fd);
		gpio_fd = open(GPIO_PATH, O_WRONLY);
	}
}

static void on_signal(int sig)
{
	(void)sig;
	stop_flag = 1;
}

static inline void ts_add_ns(struct timespec *ts, long ns)
{
	ts->tv_nsec += ns;
	while (ts->tv_nsec >= 1000000000L) {
		ts->tv_nsec -= 1000000000L;
		ts->tv_sec++;
	}
}

static void sleep_until(struct timespec *deadline, long ns)
{
	ts_add_ns(deadline, ns);
	while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, deadline, NULL) == EINTR)
		;
}

int main(int argc, char **argv)
{
	int freq = 1000;      /* PWM frequency, Hz */
	int duty = 100;       /* current duty, % */
	int duty_min = 40;    /* below ~40% a 2-wire fan may stall */
	int t_lo = 68000, t_hi = 80000; /* milli-Celsius */
	int ema = -1;
	long period_ns, on_ns;
	int i;
	struct timespec next;
	unsigned long cycles = 0;
	time_t last_stat = 0;

	for (i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--freq") && i + 1 < argc)
			freq = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--min") && i + 1 < argc)
			duty_min = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--lo") && i + 1 < argc)
			t_lo = atoi(argv[++i]) * 1000;
		else if (!strcmp(argv[i], "--hi") && i + 1 < argc)
			t_hi = atoi(argv[++i]) * 1000;
	}

	if (freq < 1)
		freq = 10;
	if (freq > 50000)
		freq = 50000;
	if (duty_min < 1)
		duty_min = 1;
	if (duty_min > 100)
		duty_min = 100;
	if (t_hi <= t_lo)
		t_hi = t_lo + 1000;

	period_ns = 1000000000L / freq;

	gpio_fd = open(GPIO_PATH, O_WRONLY);
	if (gpio_fd < 0) {
		fprintf(stderr, "fanpwm: cannot open %s: %s\n", GPIO_PATH, strerror(errno));
		return 1;
	}

	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);

	/* start at full speed so the fan definitely spins up, then settle */
	set_fan(1);
	{
		struct timespec ts = { 3, 0 };
		while (nanosleep(&ts, &ts) == -1 && errno == EINTR && !stop_flag)
			;
	}

	clock_gettime(CLOCK_MONOTONIC, &next);

	while (!stop_flag) {
		int t, target;

		/* keep the motor from stalling at low duty: full speed for 300ms
		 * once a minute */
		if (++cycles % ((unsigned long)freq * 60) == 0) {
			set_fan(1);
			{
				struct timespec ts = { 0, 300000000L };
				while (nanosleep(&ts, &ts) == -1 && errno == EINTR && !stop_flag)
					;
			}
			clock_gettime(CLOCK_MONOTONIC, &next);
		}

		t = hottest_temp();
		if (t < 0) {
			target = 100; /* fail-safe */
		} else {
			if (ema < 0)
				ema = t;
			else
				ema = ema + (t - ema) / 5;
			t = ema;
			if (t <= t_lo)
				target = duty_min;
			else if (t >= t_hi)
				target = 100;
			else
				target = duty_min + (100 - duty_min) * (t - t_lo) / (t_hi - t_lo);
		}

		if (target > duty)
			duty = target;      /* spin up immediately */
		else if (target + 5 < duty)
			duty = target;      /* spin down with a small hysteresis */

		on_ns = period_ns * duty / 100;

		/* One second worth of cycles, then re-evaluate the duty. */
		for (i = 0; i < freq && !stop_flag; i++) {
			set_fan(1);
			sleep_until(&next, on_ns);
			set_fan(0);
			sleep_until(&next, period_ns - on_ns);
			cycles++;
		}

		{
			time_t now = time(NULL);
			if (now != last_stat) {
				FILE *f = fopen(STAT_PATH, "w");
				if (f) {
					fprintf(f, "freq=%d duty=%d temp=%d ema=%d cycles=%lu\n",
						freq, duty, t, ema, cycles);
					fclose(f);
				}
				last_stat = now;
			}
		}
	}

	set_fan(1);
	close(gpio_fd);
	return 0;
}
