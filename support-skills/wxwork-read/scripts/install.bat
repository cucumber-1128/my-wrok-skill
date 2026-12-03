@echo off
chcp 65001 >nul
set PYTHONUTF8=1
set PYTHONIOENCODING=utf-8
cd /d "%~dp0"
echo Installing dependencies (pycryptodome / python-calamine / python-docx)...
python -m pip install -i https://pypi.tuna.tsinghua.edu.cn/simple pycryptodome python-calamine python-docx
echo.
echo Done. Next: run refresh.bat.
pause
