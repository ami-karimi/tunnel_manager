# عیب‌یابی و بازیابی

این سند مشکلات رایج را به‌ترتیب ریسک توضیح می‌دهد. همهٔ دستورها با `sudo` و فقط
خواندنی یا قابل‌بازگشت‌اند؛ هیچ دستوری فایروال را flush نمی‌کند و `/etc/ssh/*` را
تغییر نمی‌دهد. پیش از هر تغییر، وضعیت را ثبت کنید:

```bash
arta-gateway status
arta-gateway diagnose
```

> رابط خط فرمان انگلیسی است چون ترمینال‌ها RTL را درست نمایش نمی‌دهند. نام گزینه‌ها
> در منو انگلیسی و پایدار است.

## ۱. خطر قطع SSH و بازیابی

طراحی ابزار به‌گونه‌ای است که SSH هرگز از تونل نرود: فقط خروجی Xray علامت می‌خورد و
مسیر پیش‌فرض تغییر نمی‌کند. با این حال، اگر هنگام اعمال، SSH قطع شد:

1. **صبر کنید.** اعمال ایمن تا `SAFE_APPLY_TIMEOUT` (پیش‌فرض ۱۲۰ ثانیه) منتظر تأیید
   می‌ماند؛ اگر تأیید نرسد، نگهبان جداشده snapshot را برمی‌گرداند و SSH برمی‌گردد.
2. **از کنسول ارائه‌دهنده (VNC/Serial) وارد شوید** و `arta-gateway` را اجرا کنید؛
   سپس `arta-gateway rollback` را بزنید یا از منوی `Backup & Restore` استفاده کنید.
3. اگر کنسول هم نبود، سرور را ریبوت نکنید؛ ابتدا از پنل ارائه‌دهنده یا شبکهٔ مدیریت
   جداگانه وارد شوید.

پاک‌سازی دستی فقط در آخرین مرحله و تنها با اشیای خود ابزار:

```bash
sudo systemctl stop arta-gateway arta-gateway-watchdog.timer arta-gateway-watchdog.service 2>/dev/null
sudo systemctl stop arta-gateway-tunnel wg-quick@wg-arta 2>/dev/null   # واحد تونل
sudo ip rule show | grep 0x1a2b          # فقط نمایش؛ وجود قاعده را بررسی کنید
sudo ip rule del fwmark 0x1a2b lookup 1000 2>/dev/null
sudo nft delete table inet arta_gw 2>/dev/null       # فقط جدول خود ابزار
sudo nft delete table ip arta_gw_nat 2>/dev/null
sudo ip link delete wg-arta 2>/dev/null
```

هر دستور را فقط وقتی اجرا کنید که خروجی بررسی قبلی نشان دهد شیء وجود دارد. زنجیره‌های
`ARTA_GW_*` را هم فقط با نام کامل و کامنت `arta-gateway` حذف کنید. هرگز
`nft flush ruleset` یا `iptables -F` اجرا نکنید.

## ۲. تونل پایین است

نشانه: `arta-gateway status` تونل را down نشان می‌دهد یا `ping` سر دیگر پاسخ نمی‌دهد.

```bash
ip link show wg-arta            # برای GRE/IPIP: ip link show <TUN_NAME>
ip -4 addr show dev wg-arta
wg show wg-arta                 # فقط WireGuard
systemctl status wg-quick@wg-arta          # WireGuard
systemctl status arta-gateway-tunnel        # GRE / IPIP
journalctl -u arta-gateway-tunnel -n 50 --no-pager
```

نام‌ها و پورت‌های بالا پیش‌فرض‌اند؛ اگر `TUN_NAME` یا `WG_LISTEN_PORT` را تغییر داده‌اید،
مقدار خودتان را بگذارید.

علت‌های رایج: پیکربندی ناقص (کلید عمومی همتا یا endpoint خالی)، اشغال‌بودن پورت UDP،
فایروال میانی، یا خطای اعتبارسنجی. با `arta-gateway apply` یا از منوی
`Tunnel Management` دوباره بالا بیاورید؛ این عمل idempotent است و شیء تکراری نمی‌سازد.
برای GRE/IPIP فعال‌بودن ماژول کرنل را بررسی کنید:

```bash
lsmod | grep -E 'wireguard|gre|ipip'
sudo modprobe wireguard 2>/dev/null || true
```

## ۳. handshake برقرار نمی‌شود

`wg show wg-arta` خط `latest handshake` ندارد یا rx صفر است:

- **کلیدها:** کلید عمومی سرور در MikroTik و کلید عمومی MikroTik در
  `/etc/arta-v2ray-gateway/tunnel.conf` باید جفت باشند؛ PSK در دو طرف یکسان باشد.
- **endpoint و پورت:** `WG_PEER_ENDPOINT` و `WG_PEER_PORT` را بررسی کنید و مطمئن شوید
  UDP به پورت `WG_LISTEN_PORT` (پیش‌فرض 51820) از روتر به سرور می‌رسد.
- **فایروال مسیر:** قواعد فایروال ارائه‌دهنده یا روتر میانی ممکن است UDP را ببندند.
  با `tcpdump` (کوتاه و فقط برای بررسی) ببینید بسته می‌رسد یا نه:

```bash
sudo timeout 20 tcpdump -ni any udp port 51820
```

- **پیکربندی MikroTik:** آیا اسکریپت تولیدشده واقعاً import شده و اینترفیس و peer
  ساخته شده‌اند؟ آیا NAT و مسیر برگشت درست است؟
- **MTU مسیر انتقال:** اگر handshake برقرار می‌شود ولی داده ردوبدل نمی‌شود، به بخش
  MTU بروید.

## ۴. کلاینت‌ها اینترنت ندارند

اگر پنل و SSH سالم‌اند ولی کلاینت‌ها وصل نمی‌شوند:

1. **طبقه‌بندی را بررسی کنید:** `nft list table inet arta_gw` باید قاعدهٔ علامت‌گذاری
   را نشان دهد و شمارندهٔ آن با ترافیک کلاینت بالا برود.
2. **مسیریابی را بررسی کنید:** `ip rule show` قاعدهٔ `0x1a2b` به جدول ۱۰۰۰ و
   `ip route show table 1000` مسیر پیش‌فرض روی تونل را نشان دهد.
3. **سمت MikroTik:** NAT/masquerade روی WAN، مسیر برگشت به `LINUX_TUN_IP` و مجازبودن
   فوروارد بررسی شود.
4. **حالت failover:** با `FAILOVER_MODE=hold` در قطعی تونل ترافیک عمداً خارج نمی‌شود؛
   ابتدا تونل را برگردانید (`tunnel_up` یا منوی Tunnel).
5. **استثناها:** اگر مقصدی اشتباهاً در `EXCLUDED_DESTS` است، از منوی
   `Port & IP Exclusions` حذف یا غیرفعالش کنید.
6. **لاگ Xray:** سرویس Xray و پنل را بررسی کنید؛ خطای outbound یا DNS در آن دیده
   می‌شود.

تست تفکیکی: `arta-gateway diagnose` گزینه‌های «عبور از تونل» و «عبور از مسیر اصلی» را
جدا اجرا می‌کند تا مشخص شود مشکل در تونل است یا در مسیر اصلی.

## ۵. خطاهای DNS

نشانه: پینگ IP کار می‌کند ولی نام دامنه resolve نمی‌شود.

```bash
arta-gateway diagnose        # بخش DNS
dig @1.1.1.1 example.com +short
resolvectl status 2>/dev/null | head -30
```

- اگر resolve شدن از خود سرور کار می‌کند ولی کلاینت‌ها نه، DNS آن‌ها را به سمت سرور یا
  resolver معتبر تنظیم کنید.
- `INCLUDE_DNS=1` باعث می‌شود کوئری‌های DNS مربوط به Xray هم از تونل بروند؛ اگر
  resolver داخلی ارائه‌دهنده فقط از مسیر اصلی پاسخ می‌دهد، آن را در `EXCLUDED_DESTS`
  بگذارید.
- `DNS_SERVERS` در `config.conf` فهرست resolverهای مورد استفاده است؛ آدرس‌ها را با
  `dig` مستقیم تست کنید.
- اگر MikroTik نقش DNS دارد، دسترسی UDP/TCP پورت ۵۳ از تونل به آن و
  `allow-remote-requests` را بررسی کنید.

## ۶. نشانه‌های مشکل MTU

الگوی کلاسیک: صفحه‌های کوچک باز می‌شوند، ولی سایت‌های بزرگ، TLS handshake یا دانلود
معلق می‌ماند. علت، بزرگ‌بودن بسته نسبت به MTU تونل و مسدودبودن ICMP است.

```bash
ping -M do -s 1400 -c 2 10.200.200.2    # Path MTU را مرحله‌به‌مرحله امتحان کنید
ping -M do -s 1300 -c 2 10.200.200.2
```

راه‌حل: `TUN_MTU` را کم کنید (مثلاً ۱۴۲۰ → ۱۳۸۰ → ۱۳۶۰) و `MSS_CLAMP=1` را با
`MSS_VALUE` مناسب نگه دارید (پیش‌فرض ۱۳۶۰). پس از تغییر، `apply` و سپس تست کنید.
برای GRE/IPIP هم سربار بیشتر یعنی MTU کمتر. در صورت نیاز MSS را روی MikroTik هم کلمپ
کنید.

## ۷. تضاد با ufw / firewalld

ابزار هرگز flush سراسری انجام نمی‌دهد و در جدول/زنجیرهٔ خودش کار می‌کند، اما قواعد
«drop» موجود می‌توانند ترافیک تونل یا خروجی را ببندند:

```bash
sudo ufw status verbose           # اگر ufw فعال است
sudo firewall-cmd --state         # اگر firewalld فعال است
sudo nft list ruleset | head -60
```

- پورت UDP تونل (پیش‌فرض ۵۱۸۲۰) را در فایروال باز کنید؛ برای GRE پروتکل ۴۷ و برای
  IPIP پروتکل ۴ را مجاز کنید.
- سیاست `FORWARD` و `OUTPUT` را بررسی کنید؛ ابزار بک‌اند خود را بر اساس `FW_BACKEND`
  انتخاب می‌کند و `auto` اولویت را به nft می‌دهد.
- قواعد خود را از منوی `Firewall Management` بازسازی کنید؛ حذف فقط با نام‌های
  `arta_gw`/`ARTA_GW_*` و کامنت `arta-gateway` انجام می‌شود.
- اگر فایروال سازمانی قواعد را دوباره می‌نویسد، ترتیب اجرای unitها و منبع قواعد را
  بررسی کنید.

## ۸. 3x-ui / Xray شناسایی نمی‌شود

`arta-gateway status` نوع Xray را `unknown` نشان می‌دهد یا آمادگی classifier
تأیید نشده است:

```bash
systemctl list-units --type=service | grep -Ei 'x-ui|xray'
ps -eo pid,user,args | grep -Ei 'x-ui|xray' | grep -v grep
ss -lntp | grep -E '2053|54321|62789'   # نمونه؛ پورت واقعی را بگذارید
```

ابزار مسیر ثابتی فرض نمی‌کند؛ اگر نصب شما غیرمعمول است، مقادیر را در
`/etc/arta-v2ray-gateway/config.conf` تنظیم کنید: `XRAY_SERVICE`، `XRAY_BIN`،
`XRAY_USER`، `XRAY_UID`، `XRAY_GROUP`، `PANEL_PORT`، `PANEL_API_PORT`. سپس از منوی
`Xray Traffic Settings` دوباره تشخیص و آماده‌سازی را اجرا کنید. برای `cgroup` باید
سرویس Xray با systemd اجرا شود؛ در غیر این صورت `uid` یا `xray-mark` را انتخاب کنید.

## ۹. rollback اجرا نمی‌شود

اگر پس از اعمال، تغییرات برنگشتند:

- `SAFE_APPLY_TIMEOUT` را بررسی کنید؛ ممکن است پنجرهٔ تأیید تمام شده و بازگشت انجام
  شده باشد، یا تأیید شما دیر رسیده باشد.
- `systemctl status arta-gateway-rollback` و
  `journalctl -u arta-gateway-rollback --no-pager -n 50` را ببینید.
- وجود systemd را بررسی کنید: `test -d /run/systemd/system`؛ در کانتینر بدون
  systemd، نگهبان جداشده اجرا نمی‌شود و باید بازگشت دستی انجام دهید.
- snapshotها در `/var/lib/arta-gateway/snapshots` هستند؛ بازگشت دستی با `arta-gateway rollback`
  یا منوی `Backup & Restore` انجام می‌شود.
- اگر تأیید شما دیر رسیده و بازگشت انجام شده، تغییر را دوباره اعمال کنید.

## ۱۰. بازیابی از پشتیبان

پشتیبان‌ها در `/etc/arta-v2ray-gateway/backups` ذخیره می‌شوند و شامل فایل‌های
پیکربندی و رازها با مجوز `0600` هستند. برای بازیابی:

1. فهرست را ببینید: منوی `Backup & Restore` → `List` یا `ls -l` روی مسیر بالا.
2. پشتیبان موردنظر را انتخاب و `Restore` را اجرا کنید؛ یا از فرمان
   `arta-gateway restore` استفاده کنید.
3. پس از بازیابی، `arta-gateway apply` را اجرا و تغییرات را تأیید کنید.
4. چک‌لیست تأیید در [INSTALL.fa.md](INSTALL.fa.md) را تکرار کنید.

اگر می‌خواهید فقط یک فایل را برگردانید، از نسخهٔ داخل بستهٔ پشتیبان استفاده کنید و
پس از کپی، مجوز `0600` را حفظ کنید. پیش از هر بازیابی، یک پشتیبان تازه بگیرید تا
وضعیت فعلی هم حفظ شود.

## ۱۱. محل لاگ‌ها

| مسیر/فرمان | محتوا |
| --- | --- |
| `/etc/arta-v2ray-gateway/logs/arta-gateway.log` | لاگ عملیات ابزار (بدون رازها) |
| `journalctl -u arta-gateway` | لاگ سرویس اصلی |
| `journalctl -u arta-gateway-tunnel` | بالا/پایین‌آمدن تونل |
| `journalctl -u arta-gateway-watchdog` | پایش و هشدارها |
| `journalctl -u arta-gateway-watchdog.timer` | زمان‌بند پایش (هر ۳۰ ثانیه) |
| `journalctl -u arta-gateway-rollback` | نگهبان بازگشت |
| `dmesg \| grep -i -E 'arta\|wg'` | خطاهای کرنل و WireGuard |
| `journalctl -u x-ui` یا `-u xray` | لاگ پنل/Xray (نام سرویس خودتان) |

برای ارسال گزارش خطا، لاگ را با `arta-gateway diagnose` و خروجی `arta-gateway status`
همراه کنید؛ مقادیر حساس در لاگ با `<redacted>` جایگزین شده‌اند، اما پیش از اشتراک
گذاری یک بار مرور کنید.
