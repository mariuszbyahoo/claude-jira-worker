' run-hidden.vbs - launched by the "ClaudeJiraWorker" scheduled task every 3 minutes.
' Starts run.ps1 with no console window (0) and does not wait for it (False), so the task ends at once.
' Overlapping runs are safe: run.ps1 holds an exclusive lock file (worker.lock) and exits if another run is active.
Set sh = CreateObject("WScript.Shell")
ps1 = sh.ExpandEnvironmentStrings("%USERPROFILE%\.claude-worker\run.ps1")
sh.Run "powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """", 0, False
