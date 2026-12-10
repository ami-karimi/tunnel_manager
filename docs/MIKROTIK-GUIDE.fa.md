<div dir="rtl" align="right">

# راهنمای اتصال دروازهٔ Arta به MikroTik

> ⚠️ **هشدار مهم:** ابزار Arta Gateway هرگز به MikroTik متصل نمی‌شود و هیچ تغییری روی آن اعمال نمی‌کند. فایل‌های RouterOS فقط «تولید» می‌شوند و باید توسط اپراتور بازبینی و اجرا شوند. مسئولیت تغییرات روی روتر با اپراتور است.

این سند مکمل `templates/mikrotik/README.md` است و دستورهای واقعی تولیدشده توسط `lib/mikrotik.sh` را توضیح می‌دهد. همهٔ نمونه‌ها با مقادیر پیش‌فرض کانفیگ نوشته شده‌اند؛ در محیط شما شمارهٔ پورت، آدرس‌ها و نام اینترفیس ممکن است متفاوت باشد.

## ۱. این سند چه چیزی را می‌سازد؟

سمت لینوکس یک تونل (WireGuard، GRE یا IPIP) به MikroTik می‌سازد و فقط ترافیک خروجیِ Xray را از آن عبور می‌دهد. MikroTik ترافیک تونل را روی اینترفیس WAN خودش NAT می‌کند و به اینترنت می‌فرستد. ترافیک مدیریتی سرور (SSH، پنل، مانیتورینگ) همچنان از مسیر اصلی لینوکس عبور می‌کند.

```text
V2Ray clients
   -> Xray outbound (Linux)
   -> fwmark 0x1a2b (تنظیم‌شده در ابزار)
   -> table 1000: default dev wg-arta
   -> tunnel
   -> MikroTik: /ip firewall nat masquerade out-interface=<WAN>
   -> Internet
```

نکتهٔ کلیدی: **روی MikroTik هیچ default route ساخته نمی‌شود.** سرور لینوکس ترافیک پیش‌فرض را به داخل تونل می‌فرستد؛ MikroTik فقط آدرس متصلِ تونل را لازم دارد، NAT انجام می‌دهد و پاسخ‌ها را از همان مسیر متصل برمی‌گرداند. اضافه‌کردن default route روی MikroTik مسیر بازگشت را خراب می‌کند.

## ۲. پیش‌نیازها بر اساس نسخهٔ RouterOS

| نسخهٔ RouterOS | WireGuard | GRE | IPIP | توضیح |
| --- | --- | --- | --- | --- |
| 6.x قدیمی‌تر از 6.44 | ❌ | ✅ | ✅ | توصیه نمی‌شود؛ رفتار IPsec و keepalive قدیمی‌تر است. |
| 6.44 تا 6.49 | ❌ | ✅ | ✅ | حداقلِ توصیه‌شدهٔ شاخهٔ 6؛ IPv6 به پکیج `ipv6` نیاز دارد. |
| 7.0 | ❌ | ✅ | ✅ | WireGuard ندارد؛ به 7.1+ ارتقا دهید. |
| 7.1 و بالاتر | ✅ | ✅ | ✅ | WireGuard از 7.1 پایدار شد؛ `preshared-key` هم پشتیبانی می‌شود. |

سایر پیش‌نیازها:

* **WireGuard (فقط v7.1+):** UDP روی پورت `WG_PEER_PORT` (پیش‌فرض 51820) باید از سرور لینوکس به WAN میکروتیک قابل دسترس باشد. اینترفیس و peer هر دو در پکیج system وجود دارند و پکیج اضافه نمی‌خواهند.
* **GRE:** پروتکل IP شمارهٔ 47 باید در مسیر بین لینوکس و میکروتیک عبور کند. هیچ پورت TCP/UDP لازم نیست.
* **IPIP:** پروتکل IP شمارهٔ 4؛ در فایروال RouterOS با نام `ipencap` شناخته می‌شود. هیچ پورت TCP/UDP لازم نیست.
* **IPsec (اختیاری برای GRE/IPIP):** UDP 500 و UDP 4500 به‌همراه ESP (پروتکل 50). `allow-fast-path` باید خاموش بماند.
* **IPv6:** در RouterOS 6 باید پکیج `ipv6` نصب باشد؛ در RouterOS 7 داخل سیستم است. خروجی IPv6 به اینترنت علاوه بر آدرس تونل، مسیر و در صورت نیاز NAT66 سمت میکروتیک می‌خواهد (این ابزار NAT66 تولید نمی‌کند).
* **MSS clamp:** برای جلوگیری از گیرکردن TCP روی MTU مسیر، قاعدهٔ `change-mss clamp-to-pmtu` تولید می‌شود.

## ۳. متغیرهای قابل تنظیم

این متغیرها محیطی‌اند و قبل از اجرای ابزار export می‌شوند (یا در فایل تولیدشده دستی اصلاح می‌شوند):

| متغیر | پیش‌فرض | کاربرد |
| --- | --- | --- |
| `MT_WAN_IF` | `ether1` | نام اینترفیس WAN میکروتیک برای NAT و قاعدهٔ ورودی. **مقدار پیش‌فرض فقط جای‌نگهدار است**؛ مثلاً `pppoe-out1` یا `ether2` بگذارید. |
| `MT_GRE_KEEPALIVE` | `1` | تولید `keepalive=Ns,retries` روی اینترفیس GRE. اگر سمت لینوکس `accept_local` را تنظیم نکند، این مقدار را `0` کنید. |
| `MT_IPIP_KEEPALIVE` | `0` | keepalive روی IPIP. لینوکس به probeهای IPIP میکروتیک پاسخ نمی‌دهد، پس پیش‌فرض خاموش است. |
| `MT_KEEPALIVE_RETRIES` | `3` | تعداد تلاش keepalive (بین 1 و 10). |
| `MT_INPUT_FILTER` | `1` | افزودن قاعدهٔ acceptِ فقط-تونل به chain ورودی (و UDP 500/4500 در حالت IPsec). |
| `MT_TUNNEL_LOCAL_IP` | خالی | `local-address` اختیاری برای GRE/IPIP؛ خالی یعنی RouterOS آدرس اینترفیس خروجی را انتخاب کند. |
| `ARTA_MT_OVERWRITE` | `0` | اجازهٔ بازنویسی فایل import موجود. |

کلیدهای کانفیگ ابزار (در `tunnel.conf`) که در دستورها استفاده می‌شوند: `TUNNEL_TYPE`، `TUN_NAME`، `TUN_MTU`، `LINUX_TUN_IP`، `MIKROTIK_TUN_IP`، `TUN_PREFIX`، `LINUX_TUN_IP6`، `MIKROTIK_TUN_IP6`، `TUN_PREFIX6`، `KEEPALIVE`، `WG_LISTEN_PORT`، `WG_PEER_PORT`، `WG_PUBLIC_KEY`، `WG_PEER_PUBLIC_KEY`، `WG_PEER_PSK`، `WG_PEER_ENDPOINT`، `GRE_LOCAL`، `GRE_REMOTE`، `IPSEC_ENABLED`، `IPSEC_PSK`، `IPSEC_MODE`، `MSS_CLAMP`، `MSS_VALUE` و `PUBLIC_IP` از `config.conf`.

## ۴. تولید فایل و انتقال آن به روتر

ابزار این فایل‌ها را زیر `$ARTA_ETC/mikrotik/` می‌سازد (پیش‌فرض `/etc/arta-v2ray-gateway/mikrotik/`):

| فایل | دسترسی | کاربرد |
| --- | --- | --- |
| `arta-mikrotik-v7.rsc` | 0600 | فایل import برای RouterOS 7 |
| `arta-mikrotik-v6.rsc` | 0600 | فایل import برای RouterOS 6 (برای WireGuard فقط یادداشت توضیحی است) |
| `commands.txt` | 0600 | فقط دستورهای v7، هر دستور در یک خط، برای paste دستی |
| `README.txt` | 0640 | چک‌لیست تولیدشده، بدون هیچ کلید یا رمز |

روش تولید: از منوی ابزار گزینهٔ تولید اسکریپت MikroTik را انتخاب کنید، یا در محیط اسکریپت:

```bash
mt_validate v7                  # اعتبارسنجی کانفیگ: 0 یعنی سالم
mt_render v7                    # نمایش کامل اسکریپت v7
mt_render_import /root/arta-mikrotik-v7.rsc
mt_save                         # نوشتن هر چهار فایل
mt_render_summary               # چک‌لیست ترتیب اجرا و بررسی‌ها
mt_requirements                 # پیش‌نیاز هر نوع تونل
mt_compat_warnings 7.15.3       # هشدارهای مربوط به نسخه
```

انتقال فایل به روتر (SCP/SFTP یا پنجرهٔ Files در Winbox) و سپس در ترمینال RouterOS:

```text
/system backup save name=before-arta
/file print
/import file-name=arta-mikrotik-v7.rsc
/log print
```

**قبل از import از تنظیمات فعلی روتر backup بگیرید.** هرگز فایل v6 و v7 را هم‌زمان روی یک روتر import نکنید؛ فقط یکی را بر اساس نسخه انتخاب کنید. اگر فایل را دستی paste می‌کنید، `commands.txt` را خط‌به‌خط اجرا کنید و هر خط را قبل از Enter بخوانید.

## ۵. WireGuard (RouterOS 7.1 و بالاتر)

### ۵.۱. ساخت اینترفیس

```text
/interface/wireguard add name=wg-arta listen-port=51820 mtu=1420 comment=arta-gateway
```

`listen-port` همان `WG_PEER_PORT` است؛ یعنی پورتی که **میکروتیک** روی آن گوش می‌دهد. `mtu` از `TUN_MTU` می‌آید. با ساخت اینترفیس، RouterOS جفت‌کلید خودش را می‌سازد.

### ۵.۲. تبادل کلید

1. کلید عمومی لینوکس (`WG_PUBLIC_KEY`) در فایل تولیدشده به‌عنوان `public-key` همتای میکروتیک قرار می‌گیرد؛ نیازی به کار دستی نیست.
2. کلید عمومی میکروتیک را ببینید:

```text
/interface/wireguard print detail
```

3. همان کلید را در سرور لینوکس در `WG_PEER_PUBLIC_KEY` ثبت کنید و تونل لینوکس را بالا بیاورید. کلید خصوصی میکروتیک هرگز نباید جایی کپی شود؛ RouterOS خودش آن را نگه می‌دارد.

### ۵.۳. تعریف همتا (سمت لینوکس)

```text
/interface/wireguard/peers add interface=wg-arta public-key="<WG_PUBLIC_KEY>" preshared-key="<WG_PEER_PSK>" allowed-address=10.200.200.1/32 endpoint-address=203.0.113.5 endpoint-port=51820 persistent-keepalive=25s comment=arta-gateway
```

نکات دقیق:

* `allowed-address` **آدرس تونلِ لینوکس** است (`LINUX_TUN_IP/32` و در صورت فعال‌بودن IPv6، `LINUX_TUN_IP6/128`). هرگز `0.0.0.0/0` نیست؛ در MikroTik این فیلد یعنی «چه مبدأهایی از این همتا پذیرفته شوند و چه مقصدهایی به آن مسیر شوند».
* `endpoint-address` آدرس عمومی **لینوکس** است (`PUBLIC_IP`)، چون میکروتیک باید بتواند به لینوکس وصل شود؛ `endpoint-port` همان `WG_LISTEN_PORT` لینوکس است.
* `preshared-key` اختیاری است؛ اگر `WG_PEER_PSK` خالی باشد، این پارامتر تولید نمی‌شود. مقدار آن در گزارش‌ها نمایش داده نمی‌شود.
* `persistent-keepalive=25s` از `KEEPALIVE` می‌آید و برای باز نگه‌داشتن NAT/فایروال مفید است.

### ۵.۴. آدرس تونل

```text
/ip/address add address=10.200.200.2/30 interface=wg-arta comment=arta-gateway
/ipv6/address add address=fd00:200:200::2/64 interface=wg-arta advertise=no comment=arta-gateway
```

خط IPv6 فقط وقتی `TUN_IPV6_ENABLED=1` باشد تولید می‌شود. `advertise=no` جلوی ارسال Router Advertisement ناخواسته را می‌گیرد.

## ۶. GRE

```text
/interface/gre add name=gre-arta remote-address=203.0.113.5 mtu=1420 keepalive=25s,3 ipsec-secret="<IPSEC_PSK>" allow-fast-path=no comment=arta-gateway
```

* `remote-address` آدرس عمومی لینوکس است (`PUBLIC_IP`، یا `GRE_LOCAL` اگر تنظیم شده باشد).
* `local-address` اختیاری است. اگر روتر چند WAN دارد، با `MT_TUNNEL_LOCAL_IP` آدرس مبدأ را پین کنید؛ در غیر این صورت RouterOS آدرس اینترفیس خروجی را انتخاب می‌کند.
* `keepalive=25s,3` در v7 (و 6.22+) پشتیبانی می‌شود. **مهم:** لینوکس فقط وقتی به probeهای GRE میکروتیک پاسخ می‌دهد که روی اینترفیس تونل `accept_local=1` باشد:

```bash
sysctl -w net.ipv4.conf.wg-arta.accept_local=1
sysctl -w net.ipv4.conf.wg-arta.rp_filter=0
```

اگر نمی‌توانید این تنظیم را روی لینوکس انجام دهید، با `MT_GRE_KEEPALIVE=0` اسکریپت را دوباره تولید کنید؛ وگرنه RouterOS بعد از حدود `interval × retries` تونل را down می‌کند. (نام اینترفیس در مثال `wg-arta` است؛ از `TUN_NAME` خودتان استفاده کنید.)
* `ipsec-secret` فقط وقتی `IPSEC_ENABLED=1` باشد تولید می‌شود و یک peer دینامیک IPsec می‌سازد. در این حالت `allow-fast-path=no` هم اضافه می‌شود. در RouterOS 6.44+ مدیریت identity در `/ip/ipsec/identity` است؛ بعد از اعمال، `/ip/ipsec/peer` و `/ip/ipsec/policy` را بررسی کنید. `IPSEC_MODE=tunnel` با `ipsec-secret` حالت transport می‌سازد؛ برای tunnel واقعی باید policy را دستی تعریف کنید.
* GRE بدون IPsec **رمزنگاری نشده** است.

## ۷. IPIP

```text
/interface/ipip add name=ipip-arta remote-address=203.0.113.5 mtu=1420 comment=arta-gateway
```

* پروتکل بیرونی شمارهٔ 4 است و در فایروال RouterOS با `protocol=ipencap` match می‌شود.
* keepalive به‌صورت پیش‌فرض تولید نمی‌شود، چون لینوکس به probeهای IPIP میکروتیک پاسخ نمی‌دهد و اینترفیس بی‌دلیل down می‌شود. فقط بین دو RouterOS مقدار `MT_IPIP_KEEPALIVE=1` را تنظیم کنید.
* IPIP هم بدون IPsec رمزنگاری ندارد و فیلد GRE key را ندارد (برای GRE، `GRE_KEY` باید صفر باشد).

## ۸. NAT و مسیر بازگشت

```text
/ip/firewall/nat add chain=srcnat out-interface=ether1 action=masquerade comment=arta-gateway
```

* `out-interface=ether1` **جای‌نگهدار** است. نام واقعی WAN را در `MT_WAN_IF` بگذارید (`pppoe-out1`، `ether2`، ...).
* این قاعده باعث می‌شود ترافیک تونل با آدرس WAN میکروتیک به اینترنت برود و پاسخ‌ها به همان مسیر برگردند.
* روی MikroTik **default route اضافه نکنید**. مسیر بازگشت به لینوکس از route متصلِ آدرس تونل تأمین می‌شود. اگر کاربران LAN پشت میکروتیک هم دارید، آن‌ها از default route خود میکروتیک استفاده می‌کنند و به این قاعده کاری ندارند.
* برای IPv6، این ابزار NAT66 تولید نمی‌کند؛ اگر خروجی IPv6 می‌خواهید، مسیر و NAT66 (در نسخه‌هایی که پشتیبانی می‌کند) را جداگانه تنظیم کنید.

## ۹. MSS clamping

```text
/ip/firewall/mangle add chain=forward action=change-mss new-mss=clamp-to-pmtu tcp-flags=syn protocol=tcp passthrough=yes comment=arta-gateway
```

در صورت فعال‌بودن IPv6، همان قاعده برای `/ipv6/firewall/mangle` هم تولید می‌شود. این قاعده از گیرکردن TCP روی MTU مسیر (به‌ویژه با GRE/IPsec) جلوگیری می‌کند. اگر `MSS_CLAMP=0` باشد، فقط یک یادداشت توضیحی تولید می‌شود.

## ۱۰. فایروال ورودی

ابزار فقط قاعده‌های **accept** اضافه می‌کند و هیچ قاعده‌ای را حذف یا flush نمی‌کند:

```text
/ip/firewall/filter add chain=input in-interface=ether1 action=accept protocol=udp dst-port=51820 comment=arta-gateway
```

برای GRE به‌جای آن `protocol=gre` و برای IPIP `protocol=ipencap` تولید می‌شود. در حالت IPsec یک accept برای `protocol=udp dst-port=500,4500` هم اضافه می‌شود. اگر `MT_INPUT_FILTER=0` باشد این قاعده‌ها تولید نمی‌شوند.

نکتهٔ مهم: chain ورودی RouterOS **ترتیبی** است. اگر در انتهای chain یک `drop` دارید، قاعدهٔ accept باید بالاتر از آن قرار بگیرد؛ در غیر این صورت آن را با `place-before` جابه‌جا کنید. هرگز برای راحتی، فایروال را خاموش یا همه‌چیز را باز نکنید.

## ۱۱. اجرا و import

1. از تنظیمات فعلی backup بگیرید: `/system backup save name=before-arta`.
2. فایل `.rsc` مناسب نسخه را آپلود کنید (SCP/SFTP یا Winbox → Files).
3. قبل از import کل فایل را بخوانید؛ به‌خصوص نام WAN و آدرس‌ها را با روتر خودتان مقایسه کنید.
4. فایل را import کنید:

```text
/import file-name=arta-mikrotik-v7.rsc
/log print
```

5. در صورت امکان از Safe Mode استفاده کنید (`Ctrl+X`) تا در صورت قطع ارتباط، تغییرات برگردند.
6. اگر خطایی گرفتید، با `/system backup load name=before-arta` وضعیت قبلی را برگردانید (این کار روتر را ری‌استارت می‌کند).

## ۱۲. بررسی و تأیید

```text
/interface/wireguard print
/interface/wireguard/peers print detail
/ip/address print
/ipv6/address print
/ping 10.200.200.1 count=4
/ip/firewall/nat print
/ip/firewall/mangle print
/ip/firewall/filter print
```

* **Handshake:** در خروجی `peers print detail` مقدار `last-handshake` باید مدام به‌روز شود. اگر `never` است، تونل برقرار نشده.
* **Ping:** از میکروتیک، آدرس تونل لینوکس (`LINUX_TUN_IP`) را ping کنید و برعکس. اگر ping جواب می‌دهد ولی اینترنت نه، مشکل NAT یا مسیر است.
* **NAT:** قاعدهٔ masquerade با کامنت `arta-gateway` باید روی WAN دیده شود. از لینوکس `curl -4 ifconfig.me` بزنید؛ باید IP عمومی WAN میکروتیک را برگرداند، نه IP سرور.
* **MSS:** قاعدهٔ `change-mss clamp-to-pmtu` باید در mangle باشد.
* **مسیر بازگشت:** روی میکروتیک فقط route متصلِ آدرس تونل لازم است؛ default route تونل را حذف نکنید و برای MikroTik نسازید.
* **شمارنده‌ها:** `/ip/firewall/nat print stats` و `/ip firewall filter print stats` نشان می‌دهد ترافیک از قاعده‌ها عبور می‌کند.

## ۱۳. عیب‌یابی

### ۱۳.۱. WireGuard handshake ندارد

* کلیدها را جابه‌جا نکرده باشید: `public-key` روی میکروتیک باید کلید عمومی **لینوکس** باشد و `WG_PEER_PUBLIC_KEY` در لینوکس باید کلید عمومی **میکروتیک** باشد.
* `endpoint-address` باید IP عمومی لینوکس و `endpoint-port` باید `WG_LISTEN_PORT` باشد؛ `listen-port` میکروتیک باید `WG_PEER_PORT` باشد.
* UDP پورت میکروتیک باید از سمت لینوکس قابل دسترس باشد (فایروال ابری/ISP را هم بررسی کنید).
* اگر `preshared-key` تنظیم شده، باید در هر دو طرف دقیقاً یکسان باشد؛ در غیر این صورت handshake انجام نمی‌شود.
* `allowed-address` اشتباه (مثلاً `0.0.0.0/0` یا آدرس میکروتیک به‌جای لینوکس) باعث رد شدن ترافیک می‌شود.

### ۱۳.۲. ping روی تونل جواب نمی‌دهد

* آدرس‌های `LINUX_TUN_IP` و `MIKROTIK_TUN_IP` باید در یک subnet و متفاوت باشند و `/ip address print` هر دو را نشان دهد.
* اینترفیس باید `running` باشد (`/interface/wireguard print` یا `/interface/gre print`).
* فایروال forward میکروتیک نباید ترافیک تونل را drop کند؛ برای آزمایش، شمارندهٔ قاعده‌ها را ببینید، نه اینکه فایروال را خاموش کنید.
* روی لینوکس `rp_filter` و `accept_local` را بررسی کنید، به‌خصوص برای GRE.
* مسیرهای policy routing لینوکس (table 1000) و `ip rule` را بررسی کنید؛ ترافیک مدیریتی باید در table اصلی بماند.

### ۱۳.۳. فایل‌های بزرگ یا TLS قطع می‌شود (MTU)

* قاعدهٔ MSS clamp را فعال نگه دارید.
* MTU تونل را کم کنید (مثلاً 1360 برای IPsec یا مسیرهای محدود) و دوباره تست کنید.
* با `ping -M do -s 1400 <peer>` اندازهٔ قابل عبور را پیدا کنید و MTU را کمی کمتر بگذارید.
* برای WireGuard، سرباری حدود 60 بایت و برای GRE حدود 24 بایت است.

### ۱۳.۴. اینترنت از طریق تونل کار نمی‌کند (NAT/مسیر)

* `MT_WAN_IF` را با نام واقعی WAN جایگزین کنید؛ `ether1` فقط مثال است.
* قاعدهٔ masquerade باید در chain `srcnat` و روی اینترفیس خروجی درست باشد.
* روی MikroTik default route نسازید؛ ترافیک لینوکس با NAT و route متصل برمی‌گردد.
* از لینوکس `ip route get 1.1.1.1 mark 0x1a2b` و `ip rule` را بررسی کنید.
* اگر ISP اجازهٔ پروتکل GRE/IPIP را نمی‌دهد (یا CGNAT است)، WireGuard را انتخاب کنید.

### ۱۳.۵. GRE keepalive تونل را down می‌کند

* روی لینوکس `net.ipv4.conf.<tun>.accept_local=1` و `rp_filter=0` را تنظیم کنید، یا `MT_GRE_KEEPALIVE=0` بگذارید و دوباره تولید کنید.
* هر دو طرف باید keepalive را پشتیبانی کنند؛ probeهای RouterOS توسط لینوکسِ پیش‌فرض پاسخ داده نمی‌شوند.

### ۱۳.۶. IPsec برقرار نمی‌شود

* `IPSEC_PSK` باید در دو طرف یکسان و به‌اندازهٔ کافی قوی باشد.
* UDP 500/4500 و ESP (پروتکل 50) باید عبور کنند؛ بعضی NATها ESP را مسدود می‌کنند.
* `allow-fast-path=no` را حذف نکنید.
* در 6.44+ خروجی `/ip/ipsec/peer` و `/ip/ipsec/policy` را ببینید؛ peer دینامیک باید ساخته شود.

### ۱۳.۷. IPv6 کار نمی‌کند

* در RouterOS 6 پکیج `ipv6` را نصب کنید.
* `TUN_IPV6_ENABLED=1` و آدرس‌های `LINUX_TUN_IP6`/`MIKROTIK_TUN_IP6` را بررسی کنید.
* خروجی IPv6 به اینترنت نیاز به مسیر و NAT66 سمت میکروتیک دارد؛ این ابزار فقط آدرس تونل را می‌سازد.

## ۱۴. نکات امنیتی

* **GRE و IPIP بدون IPsec رمزنگاری ندارند.** هر کسی در مسیر می‌تواند محتوای ترافیک را ببیند. برای امنیت واقعی WireGuard را انتخاب کنید یا IPsec را فعال کنید.
* کلید خصوصی WireGuard و PSKها فقط در فایل‌های mode 0600 نگه داشته می‌شوند؛ گزارش‌ها و `README.txt` مقدار آن‌ها را چاپ نمی‌کنند.
* `preshared-key` در WireGuard لایهٔ رمزنگاری متقارن اضافه می‌کند؛ اختیاری ولی توصیه‌شده است.
* فایروال ورودی را فقط برای پروتکل/پورت تونل باز کنید؛ هرگز همه‌چیز را باز نکنید و سرویس مدیریت (Winbox/SSH/API) را محدود کنید.
* دستورها را قبل از اجرا بازبینی کنید؛ این ابزار هیچ‌وقت خودش روی MikroTik تغییری اعمال نمی‌کند و مسئولیت اجرا با اپراتور است.
* قبل از تغییر، backup بگیرید و در صورت امکان از Safe Mode استفاده کنید.
* **EoIP استفاده نمی‌شود:** EoIP یک تونل لایهٔ 2 است و برای عبور ترافیک IP این سناریو لازم نیست؛ این دروازه فقط بسته‌های IP را تونل می‌کند.

## ۱۵. مقایسهٔ سریع

| ویژگی | WireGuard | GRE + IPsec | IPIP + IPsec |
| --- | --- | --- | --- |
| رمزنگاری | ✅ همیشه | ✅ فقط با IPsec | ✅ فقط با IPsec |
| حداقل RouterOS | 7.1 | 6.44+ | 6.44+ |
| پورت/پروتکل | UDP (پیش‌فرض 51820) | IP 47 + ESP | IP 4 + ESP |
| سربار | کم | متوسط | کم |
| keepalive | ✅ `persistent-keepalive` | ✅ با accept_local در لینوکس | ❌ در لینوکس پاسخ داده نمی‌شود |
| توصیه | اولین انتخاب | سازگاری با تجهیزات قدیمی | کم‌سربار، بدون GRE key |

## ۱۶. چک‌لیست سریع

1. نسخهٔ RouterOS را بررسی کنید: WireGuard فقط 7.1+؛ GRE/IPIP از 6.44+ توصیه می‌شود.
2. `MT_WAN_IF` را با نام واقعی WAN تنظیم کنید.
3. کلیدهای WireGuard را در دو طرف جابه‌جا کنید.
4. فایل `.rsc` مناسب نسخه را تولید کنید و کل آن را بخوانید.
5. از روتر backup بگیرید و فایل را `/import` کنید.
6. `last-handshake`، آدرس‌های تونل، ping دوطرفه و قاعدهٔ NAT را بررسی کنید.
7. از لینوکس `curl -4 ifconfig.me` بزنید و IP خروجی را با WAN میکروتیک مقایسه کنید.
8. MSS clamp را فعال نگه دارید و در صورت نیاز MTU را کم کنید.
9. GRE keepalive را با `accept_local` سمت لینوکس هماهنگ کنید یا خاموشش کنید.
10. هرگز default route روی MikroTik اضافه نکنید.

</div>
