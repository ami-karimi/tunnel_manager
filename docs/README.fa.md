# Arta V2Ray Traffic Gateway

گیتوی خروجی ترافیک برای سرورهای Linux که 3x-ui / Xray روی آن‌ها اجرا می‌شود. تنها
خروجی (egress) پردازه Xray از مسیر تونل WireGuard / GRE / IPIP به روتر MikroTik
می‌رود؛ MikroTik NAT می‌کند و ترافیک را به اینترنت خارج می‌کند. ترافیک مدیریت سرور
(SSH، پنل، مانیتورینگ) از جدول مسیریابی اصلی عبور می‌کند و مسیر پیش‌فرض سیستم هرگز
تغییر نمی‌کند.

> **زبان رابط خط فرمان انگلیسی است.** ترمینال‌ها و whiptail متن راست‌به‌چپ فارسی را
> درست نمی‌چینند؛ بنابراین منو، پیام‌ها، نام کلیدهای پیکربندی و اسکریپت‌های RouterOS
> انگلیسی‌اند. مستندات فارسی و راست‌به‌چپ‌اند و بلوک‌های کد چپ‌به‌راست (LTR) می‌مانند.

## چرا این ابزار؟

اگر تمام ترافیک سرور را از تونل بفرستید، SSH و پنل هم از تونل می‌روند و با قطع تونل
دسترسی مدیریتی از دست می‌رود؛ اگر مسیر پیش‌فرض را عوض کنید، هر خطای پیکربندی می‌تواند
کل سرور را از شبکه خارج کند. این ابزار با مسیریابی سیاست‌محور و علامت‌گذاری بسته
(fwmark) فقط بسته‌های Xray را منحرف می‌کند، پس جدول اصلی و مسیر پیش‌فرض دست‌نخورده
می‌مانند و همهٔ تغییرات بدون ریبوت قابل بازگشت‌اند.

## ویژگی‌ها

- **شناسایی خودکار محیط:** سیستم‌عامل، کارت شبکه، دروازه، سرویس SSH، وضعیت فایروال و
  قابلیت‌های کرنل (WireGuard، nft، conntrack، policy routing، IPv6).
- **کشف 3x-ui / Xray:** نوع نصب، سرویس، باینری، کاربر و UID، پورت پنل و API بدون فرض
  مسیر ثابت.
- **سه روش طبقه‌بندی خروجی Xray:** `cgroup` (پیش‌فرض)، `uid` (کاربر اختصاصی سرویس) و
  `xray-mark` (علامت‌گذاری توسط Xray)؛ حالت `auto` بهترین گزینهٔ موجود را انتخاب می‌کند.
- **بازگردانی connmark:** بسته‌های NEW علامت‌خورده و در conntrack ذخیره می‌شوند، پس
  بسته‌های ESTABLISHED همان اتصال خروجی هم از تونل می‌روند؛ پاسخ اتصال‌های ورودی
  (کلاینت‌ها) علامت صفر دارد و روی جدول اصلی می‌ماند.
- **محافظ حلقه:** بسته‌های خود تونل، زیرشبکهٔ تونل، مقاصد و اینترفیس‌های مستثنی هرگز
  علامت نمی‌خورند.
- **اعمال ایمن:** snapshot → apply → verify → تأیید کاربر در بازهٔ `SAFE_APPLY_TIMEOUT`؛
  در غیر این صورت نگهبان جداشده snapshot را برمی‌گرداند.
- **تونل WireGuard / GRE / IPIP** با تولید کلید، رندر پیکربندی، بالا/پایین‌آوردن
  idempotent و تست دوطرفه؛ **IPv6 اختیاری** و **کلمپ MSS**.
- **جدول استثناهای CRUD** (مقصد، مبدأ، پورت مقصد/مبدأ، اینترفیس) با خروجی برای nft و
  iptables؛ **فایروال nft** (جدول‌های `arta_gw`/`arta_gw_nat`) یا **iptables**
  (زنجیره‌های `ARTA_GW_*` با کامنت `arta-gateway`).
- **تولید اسکریپت RouterOS v6/v7** به‌همراه فایل import از نوع `.rsc`.
- **عیب‌یابی و پایش:** پینگ تونل، مسیر، فایروال، MTU، افت بسته، traceroute، DNS، تست
  عبور از تونل/مسیر اصلی و داشبورد زندهٔ آمار.
- **پشتیبان‌گیری/بازیابی** پیکربندی و **مدیریت unitهای systemd** (نصب، حذف، وضعیت، لاگ).

## معماری در یک نگاه

```text
  V2Ray clients
        |  TCP/UDP (inbound)
        v
  +-------------------+        replies of inbound connections
  |   Xray inbound    |-------------------------------.
  +---------+---------+                               |
            | outbound sockets                      | ct mark = 0
            v                                       v
  +-------------------+                     +-------------------+
  | OUTPUT hook:      |                     | main table (254)  |
  | nft inet arta_gw |                     | default route     |
  | chain out_mark    |                     | eth0 -> Internet  |
  +---------+---------+                     +-------------------+
            | meta mark set 0x1a2b
            v
  +-------------------+
  | ip rule fwmark    |
  | 0x1a2b -> tbl 1000|
  +---------+---------+
            | default dev wg-arta
            v
  +-------------------+      +-------------+      +------------+
  | tunnel            |----->|  MikroTik   |----->| Internet   |
  | wg / gre / ipip   |      | NAT + exit  |      |            |
  +-------------------+      +-------------+      +------------+

  SSH / panel / monitoring ----------------------> main table -> Internet
```

## پیش‌نیازها

- Ubuntu 22.04 / 24.04 یا Debian 12، معماری `amd64` یا `arm64`، دسترسی root/`sudo`.
- 3x-ui یا Xray نصب‌شده و در حال اجرا روی همان سرور.
- MikroTik با RouterOS v6 یا v7، و یک زیرشبکهٔ آزاد `/30` به‌همراه پورت UDP آزاد
  (پیش‌فرض `51820` برای WireGuard). فهرست کامل در [INSTALL.fa.md](INSTALL.fa.md).

## نصب سریع

```bash
git clone <repo-url> arta-gateway && cd arta-gateway
sudo ./install.sh        # پیش‌نیازها، کپی فایل‌ها، پیکربندی اولیه
sudo arta-gateway        # منو؛ ویزارد راه‌اندازی از گزینهٔ ۱
```

نصب پیش‌فرض در `/opt/arta-gateway` است و فرمان `arta-gateway` در
`/usr/local/sbin/arta-gateway` قرار می‌گیرد.

## نقشهٔ منوها

منوی اصلی ۱۳ گزینه دارد و گزینهٔ ۰ خروج است. منو با whiptail نمایش داده می‌شود و در
نبود whiptail یا ترمینال تعاملی، همان گزینه‌ها متنی و شماره‌دار چاپ می‌شوند.

| # | گزینه | کار |
| --- | --- | --- |
| 1 | Install / Initial Setup | ویزارد راه‌اندازی و آماده‌سازی محیط |
| 2 | Tunnel Management | ساخت/حذف تونل WireGuard، GRE و IPIP، MTU و کلیدها |
| 3 | Routing Management | فعال/غیرفعال مسیریابی، حالت مسیر، IPv6 و failover |
| 4 | Firewall Management | بک‌اند، MSS clamping، محافظت مدیریت، بازسازی قواعد |
| 5 | Port & IP Exclusions | افزودن، ویرایش، حذف و خروجی‌گرفتن استثناها |
| 6 | Xray Traffic Settings | تشخیص 3x-ui/Xray، انتخاب و آماده‌سازی classifier |
| 7 | MikroTik Configuration | تولید و ذخیرهٔ اسکریپت v6/v7 و فایل `.rsc` |
| 8 | Network Diagnostics | پینگ، مسیر، فایروال، MTU، افت بسته، traceroute و DNS |
| 9 | Monitoring & Statistics | داشبورد، ترافیک rx/tx، خروجی JSON و snapshot |
| 10 | Backup & Restore | ساخت، فهرست، بازیابی، حذف، هرس و خروجی پشتیبان |
| 11 | Service Management | نصب/حذف unitها، شروع، توقف، وضعیت و لاگ |
| 12 | Configuration | مشاهده و ویرایش کلیدها با اعتبارسنجی |
| 13 | Uninstall | حذف ایمن قواعد، unitها و فایل‌ها |
| 0 | Exit | خروج |

فرمان‌های غیرتعاملی: `status`، `apply`، `teardown`، `rollback`، `backup`، `restore`،
`diagnose`، `monitor`، `mikrotik`، `version` و `help`.

## مدل امنیتی

- **مسیر پیش‌فرض تغییر نمی‌کند:** پیکربندی WireGuard با `Table = off` نوشته می‌شود و
  فقط قاعدهٔ fwmark بسته‌های علامت‌خورده را به جدول اختصاصی می‌برد.
- **مدیریت محافظت می‌شود:** SSH/پنل از مسیر اصلی می‌روند و قواعد `SSH_PROTECT`،
  `PANEL_PROTECT` و `FW_PROTECT_MANAGEMENT` مانع قطع دسترسی می‌شوند.
- **اعمال ایمن:** هر تغییر با snapshot شروع می‌شود و تا تأیید کاربر، نگهبان جداشده
  آمادهٔ بازگشت است.
- **مالکیت اشیا:** فقط جدول‌های `arta_gw`/`arta_gw_nat` و زنجیره‌های `ARTA_GW_*` با
  کامنت `arta-gateway`؛ هیچ فایروالی flush نمی‌شود و هیچ ریبوت لازم نیست.
- **رازها:** کلید خصوصی، PSK و گذرواژه‌ها با مجوز `0600` و نوشتن اتمیک ذخیره و در لاگ
  با `<redacted>` جایگزین می‌شوند؛ `/etc/ssh/*` هرگز ویرایش نمی‌شود.

## مسیرهای مهم

| مسیر | کاربرد |
| --- | --- |
| `/opt/arta-gateway` | فایل‌های برنامه |
| `/etc/arta-v2ray-gateway` | `config.conf`، `tunnel.conf`، `routing.conf`، `firewall.conf`، `exclusions.conf` |
| `/etc/arta-v2ray-gateway/backups` | پشتیبان‌های پیکربندی |
| `/etc/arta-v2ray-gateway/logs/arta-gateway.log` | لاگ عملیات |
| `/etc/arta-v2ray-gateway/mikrotik` | اسکریپت‌های RouterOS |
| `/etc/wireguard/wg-arta.conf` | WireGuard (0600، `Table = off`) |
| `/var/lib/arta-gateway` | وضعیت و snapshotها |
| `/run/arta-gateway` | قفل‌ها و فایل‌های زمان اجرا |
| `/etc/systemd/system/arta-gateway*.service` و `*.timer` | unitهای سرویس، تونل و نگهبان |

## مستندات

- [INSTALL.fa.md](INSTALL.fa.md) — نصب، ویزارد اولین اجرا، بازبینی، ارتقا و حذف.
- [ARCHITECTURE.fa.md](ARCHITECTURE.fa.md) — جریان بسته، مسیریابی، connmark، تونل‌ها،
  ترتیب unitها و snapshot.
- [TROUBLESHOOTING.fa.md](TROUBLESHOOTING.fa.md) — عیب‌یابی و بازیابی.
- [TESTING.fa.md](TESTING.fa.md) — ماتریس ۲۰ سناریوی آزمون.
- [MIKROTIK-GUIDE.fa.md](MIKROTIK-GUIDE.fa.md) — راهنمای گام‌به‌گام پیکربندی روتر.
- [CONTRACT.md](CONTRACT.md) — قرارداد توسعه (انگلیسی).

## محدودیت‌ها

- فقط خروجی Xray مسیریابی می‌شود؛ سایر سرویس‌ها به‌صورت پیش‌فرض از مسیر اصلی می‌روند.
- IPv6 پیش‌فرض خاموش است و باید صریحاً فعال شود؛ RouterOS قدیمی‌تر از v6 پشتیبانی
  نمی‌شود.
- WireGuard روی RouterOS v6 وجود ندارد؛ برای روترهای v6 از GRE یا IPIP استفاده
  کنید.
- بدون whiptail، منو متنی است و checklist در دسترس نیست.
