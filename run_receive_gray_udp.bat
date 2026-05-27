@echo off
cd /d "%~dp0"
python receive_gray_udp.py --board-ip 192.168.1.10 --bind-ip 0.0.0.0 --port 1234
pause
