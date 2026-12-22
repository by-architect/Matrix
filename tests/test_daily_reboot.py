"""Test the phone schedule with Android's restart command replaced by a mock."""

import errno
import sys
import tempfile
import unittest
from datetime import datetime, time, timedelta
from pathlib import Path
from unittest.mock import patch
from zoneinfo import ZoneInfo

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules/android/services/daily-reboot"))
import daily_reboot as reboot


class DailyReboot(unittest.TestCase):
    alarm = datetime(2026, 12, 23, 3, tzinfo=ZoneInfo("Europe/Istanbul"))

    def test_only_future_restarts(self):
        self.assertEqual(reboot.next_alarm(self.alarm - timedelta(seconds=1), time(3)), self.alarm)
        for now in (self.alarm, self.alarm + timedelta(minutes=10)):
            self.assertEqual(reboot.next_alarm(now, time(3)), self.alarm + timedelta(days=1))
        self.assertEqual(reboot.next_alarm(self.alarm, time(9, 15)).time(), time(9, 15))

    @patch.object(reboot.subprocess, "run")
    def test_once_per_date_even_after_restart(self, run):
        with tempfile.TemporaryDirectory() as folder, patch("builtins.print"):
            last = Path(folder) / "last"
            reboot.reboot_if_due(self.alarm, self.alarm + timedelta(seconds=2), last)
            reboot.reboot_if_due(self.alarm, self.alarm, last)
            run.assert_called_once_with(["/system/bin/svc", "power", "reboot"], check=True)
            tomorrow = self.alarm + timedelta(days=1)
            reboot.reboot_if_due(tomorrow, tomorrow, last)
            self.assertEqual(run.call_count, 2)

    @patch.object(reboot.subprocess, "run")
    def test_missed_minute_and_skipped_local_time(self, run):
        with tempfile.TemporaryDirectory() as folder:
            last = Path(folder) / "last"
            reboot.reboot_if_due(self.alarm, self.alarm + timedelta(minutes=1), last)
            missing = datetime(2026, 3, 29, 3, tzinfo=ZoneInfo("Europe/Helsinki"))
            actual = datetime.fromtimestamp(missing.timestamp(), missing.tzinfo)
            reboot.reboot_if_due(missing, actual, last)
            run.assert_not_called()
            self.assertFalse(last.exists())

    def test_reschedule_on_clock_or_zone_change(self):
        with patch.object(reboot, "os") as os, patch.object(reboot.select, "select") as wait:
            wait.return_value = ([1], [], [])
            os.read.side_effect = OSError(errno.ECANCELED, "Time changed")
            self.assertFalse(reboot.wait_until(self.alarm))
            os.close.assert_called_once_with(os.timerfd_create.return_value)
            wait.return_value = ([], [], [])
            with patch.object(reboot, "phone_now", return_value=self.alarm.astimezone(ZoneInfo("UTC"))):
                self.assertFalse(reboot.wait_until(self.alarm))
            self.assertEqual(os.close.call_count, 2)


if __name__ == "__main__":
    unittest.main()
