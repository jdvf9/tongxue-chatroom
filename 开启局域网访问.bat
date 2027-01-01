@echo off
chcp 65001 >nul
echo 正在为「同学聊天室」添加局域网入站放行规则（TCP 53320）...
netsh advfirewall firewall add rule name="同学聊天室 TCP 53320" dir=in action=allow protocol=TCP localport=53320 profile=any >nul && echo 成功：局域网设备现在可以访问 http://本机IP:53320/ || echo 失败：请右键本文件选择「以管理员身份运行」
pause
