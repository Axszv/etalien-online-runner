@echo off
cd /d I:\Codex\acc\etalien-automation
echo early-close> experiments\mode.txt
"D:\Application\Git\cmd\git.exe" add experiments\mode.txt
"D:\Application\Git\cmd\git.exe" -c user.name=WorkBuddy -c user.email=workbuddy@local commit --allow-empty -m "Run early-close ad experiment"
"D:\Application\Git\cmd\git.exe" -c http.proxy=http://127.0.0.1:10808 push
if errorlevel 1 "D:\Application\Git\cmd\git.exe" push
