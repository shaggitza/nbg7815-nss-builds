/*
 * fanpwm - temperature driven fan controller for the ZyXEL NBG7815 (OpenWrt)
 *
 * Hardware (from the ZyXEL GPL DTS):
 *   GPIO21 - FAN1 enable, driven as PWM through the kernel "pwm-gpio" driver
 *   GPIO22 - FAN2 enable (this unit has no second fan)
 *   GPIO25 - FAN1 tachometer (2 pulses per revolution)
 *   GPIO26 - FAN2 tachometer (not populated)
 *
 * The PWM is generated in the kernel (hrtimer, 25 kHz by default), so the
 * motor runs smooth and silently below full speed. The tachometer is sampled
 * on a 1 ms tick (the sysfs GPIO poll() interface returns POLLERR on this
 * SoC), which lets us detect a stalled fan instead of guessing.
 *
 * Duty follows the hottest sensor with an exponential moving average:
 * duty_min below --lo, ramping to 100% at --hi. If the tach reports 0 RPM
 * while the fan is driven, the daemon forces 100% and logs a stall.
 * On SIGTERM/SIGINT the fan is left at 100%.
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define STAT_PATH "/tmp/fanpwm.stat"
#define LOG_PATH "/tmp/fanpwm.log"

#define TACH_GPIO 25
#define TACH_PULSES_PER_REV 2
#define TICK_NS 1000000L /* 1 ms */

static volatile sig_atomic_t stop_flag = 0;
static int tach_fd = -1;
static int tach_prev = -1;
static long tach_edges = 0;
static long tach_edges_total = 0;

static char pwm_dir[300];
static int duty_fd = -1;
static long pwm_period_ns = 40000; /* 25 kHz */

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

static void write_file(const char *path, const char *val)
{
	int fd = open(path, O_WRONLY);
	if (fd < 0)
		return;
	if (write(fd, val, strlen(val)) < 0) { /* ignore */ }
	close(fd);
}

static long ts_diff_ns(const struct timespec *a, const struct timespec *b)
{
	return (a->tv_sec - b->tv_sec) * 1000000000L + (a->tv_nsec - b->tv_nsec);
}

/* find the TLMM gpiochip base so we can export the tach pin by number */
static int tlmm_base(void)
{
	DIR *d = opendir("/sys/class/gpio");
	struct dirent *e;
	char path[300], buf[64];

	if (!d)
		return -1;
	while ((e = readdir(d))) {
		int fd, n;
		if (strncmp(e->d_name, "gpiochip", 8))
			continue;
		snprintf(path, sizeof(path), "/sys/class/gpio/%s/label", e->d_name);
		fd = open(path, O_RDONLY);
		if (fd < 0)
			continue;
		n = read(fd, buf, sizeof(buf) - 1);
		close(fd);
		if (n <= 0)
			continue;
		buf[n] = 0;
		if (!strstr(buf, "pinctrl"))
			continue;
		snprintf(path, sizeof(path), "/sys/class/gpio/%s/base", e->d_name);
		fd = open(path, O_RDONLY);
		if (fd < 0)
			continue;
		n = read(fd, buf, sizeof(buf) - 1);
		close(fd);
		closedir(d);
		if (n <= 0)
			return -1;
		buf[n] = 0;
		return atoi(buf);
	}
	closedir(d);
	return -1;
}

static int tach_open(void)
{
	char path[300], num[16];
	int base = tlmm_base();
	int gpio;

	if (base < 0)
		return -1;
	gpio = base + TACH_GPIO;

	snprintf(num, sizeof(num), "%d", gpio);
	write_file("/sys/class/gpio/export", num);
	snprintf(path, sizeof(path), "/sys/class/gpio/gpio%d/direction", gpio);
	write_file(path, "in");
	snprintf(path, sizeof(path), "/sys/class/gpio/gpio%d/edge", gpio);
	write_file(path, "none");
	snprintf(path, sizeof(path), "/sys/class/gpio/gpio%d/value", gpio);
	tach_fd = open(path, O_RDONLY);
	return tach_fd < 0 ? -1 : 0;
}

static void tach_sample(void)
{
	char b;

	if (tach_fd < 0)
		return;
	if (lseek(tach_fd, 0, SEEK_SET) != 0)
		return;
	if (read(tach_fd, &b, 1) != 1)
		return;
	if (b == '1' && tach_prev == 0) {
		tach_edges++;
		tach_edges_total++;
	}
	tach_prev = (b == '1');
}

/* find /sys/class/pwm/pwmchipN, export channel 0 and configure it */
static int pwm_open(void)
{
	DIR *d = opendir("/sys/class/pwm");
	struct dirent *e;
	char path[300];

	if (!d)
		return -1;
	while ((e = readdir(d))) {
		if (strncmp(e->d_name, "pwmchip", 7))
			continue;
		snprintf(pwm_dir, sizeof(pwm_dir), "/sys/class/pwm/%s/pwm0", e->d_name);
		if (access(pwm_dir, F_OK) != 0) {
			snprintf(path, sizeof(path), "/sys/class/pwm/%s/export", e->d_name);
			write_file(path, "0");
		}
		if (access(pwm_dir, F_OK) == 0) {
			char val[32];

			snprintf(path, sizeof(path), "%s/period", pwm_dir);
			snprintf(val, sizeof(val), "%ld", pwm_period_ns);
			write_file(path, val);
			snprintf(path, sizeof(path), "%s/duty_cycle", pwm_dir);
			write_file(path, "0");
			snprintf(path, sizeof(path), "%s/enable", pwm_dir);
			write_file(path, "1");
			snprintf(path, sizeof(path), "%s/duty_cycle", pwm_dir);
			duty_fd = open(path, O_WRONLY);
			closedir(d);
			return duty_fd < 0 ? -1 : 0;
		}
	}
	closedir(d);
	return -1;
}

static void pwm_set(int duty)
{
	char val[32];
	long ns;

	if (duty < 0)
		duty = 0;
	if (duty > 100)
		duty = 100;
	ns = pwm_period_ns * duty / 100;
	snprintf(val, sizeof(val), "%ld", ns);
	if (duty_fd >= 0 && lseek(duty_fd, 0, SEEK_SET) == 0)
		write(duty_fd, val, strlen(val));
}

static void on_signal(int sig)
{
	(void)sig;
	stop_flag = 1;
}

static void log_line(const char *fmt, ...)
{
	char buf[256];
	va_list ap;
	FILE *f;

	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);

	f = fopen(LOG_PATH, "a");
	if (f) {
		fprintf(f, "%s", buf);
		fclose(f);
	}
}

int main(int argc, char **argv)
{
	int freq = 25000;     /* PWM frequency, Hz (above the audio band) */
	int duty = 100;       /* current duty, % */
	int duty_min = 35;    /* minimum duty, raised automatically if needed */
	int t_lo = 68000, t_hi = 80000; /* milli-Celsius */
	int off_below = 0;    /* 0 = never turn the fan fully off */
	int fan_enabled = 1;
	int ema = -1;
	int rpm = 0;
	int zero_rpm_ticks = 0;
	int stall_count = 0;
	int force_full_ticks = 0;
	int i;
	struct timespec now, sec_start;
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
		else if (!strcmp(argv[i], "--off-below") && i + 1 < argc)
			off_below = atoi(argv[++i]) * 1000;
	}

	if (freq < 10)
		freq = 10;
	if (freq > 200000)
		freq = 200000;
	if (duty_min < 1)
		duty_min = 1;
	if (duty_min > 100)
		duty_min = 100;
	if (t_hi <= t_lo)
		t_hi = t_lo + 1000;

	pwm_period_ns = 1000000000L / freq;

	if (pwm_open() < 0) {
		fprintf(stderr, "fanpwm: no pwm-gpio channel found\n");
		return 1;
	}
	if (tach_open() < 0)
		log_line("fanpwm: tachometer (gpio%d) unavailable, running open loop\n", TACH_GPIO);

	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);

	/* start at full speed so the fan definitely spins up, then settle */
	pwm_set(100);
	{
		struct timespec ts = { 3, 0 };
		while (nanosleep(&ts, &ts) == -1 && errno == EINTR && !stop_flag)
			;
	}
	pwm_set(duty);

	clock_gettime(CLOCK_MONOTONIC, &sec_start);

	while (!stop_flag) {
		tach_sample();
		clock_gettime(CLOCK_MONOTONIC, &now);

		if (ts_diff_ns(&now, &sec_start) >= 1000000000L) {
			long dt = ts_diff_ns(&now, &sec_start);
			int t, target;

			rpm = (int)((tach_edges * 60L * 1000000000L) /
				    ((long)TACH_PULSES_PER_REV * dt));
			tach_edges = 0;
			sec_start = now;

			t = hottest_temp();

			/* optional: stop the fan completely while the box is cool,
			 * with 3 C hysteresis so it does not chatter */
			if (off_below > 0 && t > 0) {
				if (!fan_enabled && t >= off_below)
					fan_enabled = 1;
				else if (fan_enabled && t < off_below - 3000)
					fan_enabled = 0;
			}

			if (off_below > 0 && !fan_enabled) {
				target = 0;
			} else if (t < 0) {
				target = 100;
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

			if (force_full_ticks > 0) {
				target = 100;
				force_full_ticks--;
			}

			if (target > duty)
				duty = target;
			else if (target + 5 < duty)
				duty = target;

			pwm_set(duty);

			if (duty > 5 && rpm < 1000) {
				if (++zero_rpm_ticks >= 3) {
					zero_rpm_ticks = 0;
					force_full_ticks = 15;
					stall_count++;
					if (duty_min < 50)
						duty_min += 5;
					log_line("fanpwm: stall at duty %d%%, forcing 100%%\n", duty);
				}
			} else {
				zero_rpm_ticks = 0;
			}

			if (time(NULL) != last_stat) {
				FILE *f = fopen(STAT_PATH, "w");
				if (f) {
					fprintf(f, "freq=%d duty=%d temp=%d ema=%d rpm=%d edges=%ld stalls=%d\n",
						freq, duty, t, ema, rpm, tach_edges_total, stall_count);
					fclose(f);
				}
				last_stat = time(NULL);
			}
		}

		{
			struct timespec ts = { 0, TICK_NS };
			nanosleep(&ts, NULL);
		}
	}

	pwm_set(100);
	if (duty_fd >= 0)
		close(duty_fd);
	if (tach_fd >= 0)
		close(tach_fd);
	return 0;
}
