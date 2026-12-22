"""Wake a sleeping Android phone for one restart per local calendar day."""

import errno
import os
import select
import subprocess
import sys
from datetime import datetime, time, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo


CLOCK_REALTIME_ALARM = 8  # Linux wake-up clock, available to Nixup's root services.


def phone_now():
    zone = subprocess.check_output(
        ["/system/bin/getprop", "persist.sys.timezone"], text=True
    ).strip()
    return datetime.now(ZoneInfo(zone))


def next_alarm(now, at):
    alarm = datetime.combine(now.date(), at, now.tzinfo)
    # A boot or rebuild at or after the scheduled time must wait until tomorrow.
    if alarm.timestamp() <= now.timestamp():
        alarm += timedelta(days=1)
    return alarm


def wait_until(alarm):
    fd = os.timerfd_create(CLOCK_REALTIME_ALARM)
    try:
        os.timerfd_settime(
            fd,
            flags=os.TFD_TIMER_ABSTIME | os.TFD_TIMER_CANCEL_ON_SET,
            initial=alarm.timestamp(),
        )
        # This timeout only runs while awake. Recheck the time zone when travelling.
        while not select.select([fd], [], [], 300)[0]:
            if phone_now().tzinfo != alarm.tzinfo:
                return False
        os.read(fd, 8)
        return True
    except OSError as exc:
        if exc.errno == errno.ECANCELED:  # The system clock was set.
            return False
        raise
    finally:
        os.close(fd)


def reboot_if_due(alarm, now, last):
    # Skip late wakeups and nonexistent local times during a clock change.
    if now.strftime("%Y-%m-%d %H:%M") != alarm.strftime("%Y-%m-%d %H:%M"):
        return
    day = now.date().isoformat()
    if last.exists() and last.read_text() == day:
        return
    # Save the date before asking Android to shut down, even if the clock later repeats.
    last.write_text(day)
    print("Requesting Android restart", now.isoformat())
    subprocess.run(["/system/bin/svc", "power", "reboot"], check=True)


def main(at):
    last = Path("/var/lib/daily-reboot/last")
    while True:
        alarm = next_alarm(phone_now(), at)
        print("Next restart", alarm.isoformat())
        if wait_until(alarm):
            reboot_if_due(alarm, phone_now(), last)


if __name__ == "__main__":
    main(time.fromisoformat(sys.argv[1]))
