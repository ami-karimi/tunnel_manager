# معماری و طراحی داخلی

این سند توضیح می‌دهد بسته‌ها چگونه از سرور عبور می‌کنند، چرا مسیر پیش‌فرض دست‌نخورده
می‌ماند و هر بخش چگونه قابل بازگشت است. همهٔ مقادیر از `/etc/arta-v2ray-gateway/`
خوانده می‌شوند؛ هیچ مسیر، پورت یا UID در کد سخت‌کد نشده است.

> نام‌های فنی، کلیدها و بلوک‌های کد انگلیسی و چپ‌به‌راست‌اند؛ توضیح‌ها فارسی و
> راست‌به‌چپ. رابط کاربری انگلیسی است چون ترمینال‌ها RTL را درست نمایش نمی‌دهند.

## ۱. جریان بسته

سه نوع ترافیک روی سرور وجود دارد:

1. **ورودی کلاینت‌ها به Xray:** بسته روی سوکت inbound می‌آید و پاسخ روی همان اتصال
   برمی‌گردد. این پاسخ‌ها علامت صفر دارند، پس از جدول اصلی و با IP خود سرور خارج
   می‌شوند؛ این برای درست‌کارکردن کلاینت حیاتی است.
2. **خروجی Xray:** Xray سوکت خروجی باز می‌کند و بستهٔ آن در hook خروجی (OUTPUT) جدول
   اختصاصی ما با cgroup، uid یا mark شناسایی می‌شود.
3. **ترافیک مدیریتی (SSH، پنل، مانیتورینگ، DNS سرور):** هیچ قاعدهٔ ما را رد نمی‌کند و
   همیشه از جدول اصلی می‌رود.

```text
client --TCP--> [Xray inbound] --reply--> main table (eth0) --> client
                      |
                      | accept / connect
                      v
               [Xray outbound socket]
                      |
                      v
            nft inet arta_gw / chain out_mark
            (cgroup | uid | sockopt mark)
                      |  meta mark set 0x1a2b
                      |  ct mark set meta mark   (NEW)
                      v
            ip rule fwmark 0x1a2b lookup 1000
                      |
                      v
            table 1000: default dev wg-arta
                      |
                      v
            [ tunnel ] --> [ MikroTik NAT ] --> Internet
```

## ۲. مسیریابی سیاست‌محور

مسیر پیش‌فرض در جدول `main` (شمارهٔ ۲۵۴) باقی می‌ماند. ابزار یک قاعدهٔ `ip rule`
اضافه می‌کند که فقط بسته‌های دارای fwmark مشخص را به جدول `ROUTE_TABLE_ID` (پیش‌فرض
`1000`) می‌فرستد:

```text
fwmark = FW_MARK (default 0x1a2b), mask = FW_MARK_MASK (default 0xffffffff)
ip rule  : fwmark 0x1a2b/0xffffffff lookup 1000
table 1000: default dev <TUN_NAME>  # only for marked packets
```

قاعده با اولویت اختصاصی پیش از قاعدهٔ جدول `main` قرار می‌گیرد و تنها بر بسته‌های
علامت‌خورده اثر دارد. جدول ۱۰۰۰ از جدول‌های رزروشده (253/254/255) نیست و مقدار
رزروشده پذیرفته نمی‌شود. مسیر مستقیم دو سر تونل هم در همین جدول نگه داشته می‌شود تا
پاسخ‌های تونل به مسیر اشتباه نروند. چون بستهٔ بدون علامت هرگز تغییر مسیر نمی‌دهد،
خطای پیکربندی نمی‌تواند SSH یا پنل را قطع کند.

## ۳. طبقه‌بندی خروجی Xray

کلید `CLASSIFIER` روش تشخیص بسته‌های Xray را تعیین می‌کند:

| مقدار | روش | نیازمندی |
| --- | --- | --- |
| `cgroup` | تطبیق `socket cgroupv2` در nft | cgroup v2 و nft پشتیبان |
| `uid` | تطبیق `meta skuid` با UID سرویس | کاربر اختصاصی Xray |
| `xray-mark` | خود Xray مقدار `SO_MARK` می‌گذارد (`sockopt.mark`) | پیکربندی Xray |
| `auto` | انتخاب خودکار: cgroup، سپس uid، سپس xray-mark | — |

> **نکتهٔ مهم دربارهٔ دقت تفکیک:** در نصب‌های 3x-ui، پنل و Xray در یک سرویس و یک
> cgroup اجرا می‌شوند؛ بنابراین در حالت `cgroup` (و همچنین `uid`) ترافیک خروجی خودِ پنل
> نیز در صورت ایجاد اتصال جدید، mark می‌شود. این ترافیک معمولاً بسیار کم است (بررسی
> به‌روزرسانی، دریافت گواهی) و عبور آن از MikroTik مشکلی ایجاد نمی‌کند، اما اگر
> می‌خواهید فقط خودِ Xray mark شود، از حالت `xray-mark` (sockopt.mark) استفاده کنید یا
> پنل و Xray را در دو سرویس/کاربر جدا اجرا کنید. ترافیک مدیریتی SSH هرگز mark نمی‌شود،
> چون sshd در cgroup و UID دیگری اجرا می‌شود.

در حالت `cgroup` ابزار slice با نام `XRAY_SLICE` (پیش‌فرض `arta-xray.slice`) و drop-in
لازم را می‌سازد، سرویس Xray را ری‌استارت می‌کند و با `xray_classifier_state` آمادگی را
بررسی می‌کند. در حالت `uid` کاربر و drop-in سرویس ساخته می‌شود. در حالت `xray-mark`
قطعهٔ JSON از `xray_mark_snippet` تولید و با `xray_verify_mark` تأیید می‌شود. هر سه
حالت با `xray_revert_classifier` قابل بازگشت‌اند.

نمونهٔ مفهومی قاعده (نام‌های واقعی `arta_gw`/`ARTA_GW_*` هستند):

```text
chain out_mark {                        # type filter hook output priority mangle
    oifname "wg-arta" return                             # loop guard
    ip daddr @excl_dst4 return                           # exclusions
    ct mark & 0xffffffff == 0x1a2b meta mark set 0x1a2b   # restore
    meta nfproto ipv4 ct state new socket cgroupv2 level 1 "arta-xray.slice" \
        meta mark set 0x1a2b ct mark set 0x1a2b           # classify + save
}
```

## ۴. بازگردانی connmark

طبقه‌بندی سوکتی برای بستهٔ اول کافی است، اما همهٔ بسته‌های یک اتصال همیشه از مسیر سوکت
عبور نمی‌کنند (بسته‌های کنترلی، بسته‌های تولیدشده توسط کرنل، بسته‌های پس از بسته‌شدن
سوکت). برای یکدستی، علامت در conntrack ذخیره و بازیابی می‌شود:

- بستهٔ `NEW` که Xray آغاز کرده: `meta mark set 0x1a2b` و `ct mark set meta mark`.
- بسته‌های `ESTABLISHED` همان اتصال: `meta mark set ct mark`.
- پاسخ اتصال‌های **ورودی** (کلاینت‌ها) `ct mark` صفر دارند و دست‌نخورده می‌مانند.

نتیجه: بسته‌های خروجی Xray در هر دو جهت از تونل می‌روند، ولی پاسخ اتصال‌های ورودی روی
جدول اصلی می‌ماند. اگر `FW_CONNTRACK_RESTORE=0` باشد ممکن است بخشی از بسته‌های یک
اتصال از مسیر اصلی بروند و کلاینت قطع شود؛ پیش‌فرض روشن است.

## ۵. جلوگیری از حلقه

اگر بستهٔ خود تونل هم علامت بخورد، دور خودش می‌چرخد و تونل قطع می‌شود. با
`LOOP_GUARD=1` این موارد پیش از علامت‌گذاری مستثنا می‌شوند:

- بسته‌هایی که اینترفیس خروجی‌شان خود تونل است (`oifname <TUN_NAME>`).
- مقصد برابر `MIKROTIK_TUN_IP` یا داخل زیرشبکهٔ تونل.
- مقاصد `EXCLUDED_DESTS`، مبدأهای `EXCLUDED_SRCS` و اینترفیس‌های `EXCLUDED_IFACES`.
- بسته‌های انتقال تونل: UDP به `WG_PEER_ENDPOINT:WG_PEER_PORT` برای WireGuard، پروتکل
  GRE و پروتکل IPIP. این بسته‌ها را کرنل می‌سازد و باید از جدول اصلی بروند.

## ۶. استثناها

جدول استثناها در `exclusions.conf` نگهداری و از منوی `Port & IP Exclusions` مدیریت
می‌شود. هر رکورد `kind` (`dst|src|dport|sport|iface`)، `proto`، `port`، `address`،
`iface`، `enabled` و `comment` دارد (قالب فایل: `EXCL|id|kind|proto|port|address|iface|enabled|comment`)
و با `excl_export_nft`/`excl_export_ipt` به قواعد
فایروال تبدیل می‌شود. استثنای مقصد یعنی «این مقصد از تونل نرود»؛ استثنای اینترفیس
یعنی «ترافیک این اینترفیس علامت نخورد». کاربردها: IP مدیریت، سرویس‌های داخلی و
شبکهٔ ارائه‌دهنده.

## ۷. حالت‌های failover

کلید `FAILOVER_MODE` رفتار بسته‌های علامت‌خورده را هنگام قطع تونل تعیین می‌کند:

| مقدار | رفتار | اثر |
| --- | --- | --- |
| `hold` | بسته‌ها روی جدول ۱۰۰۰ می‌مانند و مسیر جایگزین ندارند | اتصال‌ها قطع/معلق؛ IP سرور لو نمی‌رود |
| `main` | بازگشت خودکار به جدول اصلی | سرویس پایدار اما IP واقعی سرور دیده می‌شود |
| `drop` | بسته‌ها صریحاً دور ریخته می‌شوند | توقف سریع و قطعی؛ جلوگیری از نشت |

پیش‌فرض `hold` است تا در قطعی تونل، ترافیک Xray از مسیر اصلی خارج نشود. نگهبان
(`arta-gateway-watchdog` با timer) وجود قاعده و وضعیت تونل را بررسی می‌کند، در صورت
نبود قاعده مسیریابی را دوباره اعمال می‌کند و حالت failover را در
`/var/lib/arta-gateway/runtime/failover.state` ثبت می‌کند.

## ۸. ترتیب unitهای systemd

unitها از `templates/systemd/` رندر و در `/etc/systemd/system/` نصب می‌شوند:

```text
network-online.target
        |
        +--> wg-quick@wg-arta.service      # فقط WireGuard
        +--> arta-gateway-tunnel.service   # فقط GRE / IPIP
        |
        v
arta-gateway.service  -->  arta-gateway-watchdog.timer  -->  arta-gateway-watchdog.service
```

`arta-gateway.service` با `After=network-online.target @TUN_UNIT@` بعد از واحد تونل اجرا می‌شود،
`ExecStart=__apply` و `ExecStop=__teardown` دارد و watchdog با timer هر ۳۰ ثانیه اجرا
می‌شود. قالب‌ها نام تونل و مسیر باینری را از پیکربندی می‌گیرند. حذف unitها با
`svc_remove_units` و پس از `daemon-reload` انجام می‌شود.

## ۹. snapshot و rollback

هر تغییر از مسیر «snapshot → apply → verify → confirm» می‌گذرد:

1. **snapshot:** وضعیت اشیای متعلق به ابزار (قواعد `ip rule`، مسیرهای جدول اختصاصی،
   جدول‌های nft، زنجیره‌های iptables، فایل‌های sysctl و unitها) در
   `/var/lib/arta-gateway/snapshots` ذخیره می‌شود.
2. **apply:** قواعد جدید اعمال می‌شوند.
3. **verify:** وجود قاعده‌ها، بالا بودن تونل و دست‌نخورده‌ماندن مسیر پیش‌فرض بررسی
   می‌شود.
4. **confirm:** کاربر باید ظرف `SAFE_APPLY_TIMEOUT` (پیش‌فرض ۱۲۰ ثانیه) تأیید کند.

اگر تأیید نرسد، نگهبان جداشدهٔ `arta-gateway-rollback` snapshot را بازمی‌گرداند تا حتی
با قطع SSH سیستم به حالت قبل برگردد. بازگشت دستی با `arta-gateway rollback` یا از
منوی `Backup & Restore` انجام می‌شود. در محیط بدون systemd، نگهبان خودکار اجرا نمی‌شود و
بازگشت دستی جایگزین می‌شود.

## ۱۰. چرا مسیر پیش‌فرض تغییر نمی‌کند؟

- پیکربندی WireGuard با `Table = off` در `/etc/wireguard/wg-arta.conf` نوشته می‌شود؛
  یعنی `wg-quick` مسیر پیش‌فرض نمی‌سازد.
- هیچ‌گاه `ip route replace default` یا `ip route add default` در جدول `main` اجرا
  نمی‌شود.
- مسیر پیش‌فرض فقط در جدول `ROUTE_TABLE_ID` است و تنها بسته‌های علامت‌خورده به آن
  می‌رسند.
- flush سراسری فایروال انجام نمی‌شود؛ حذف فقط روی جدول/زنجیره‌های خودمان
  (`arta_gw`، `arta_gw_nat`، `ARTA_GW_*`) انجام می‌شود.

بنابراین حتی اگر همهٔ قواعد ابزار اشتباه باشند، SSH و پنل از جدول اصلی کار می‌کنند.

## ۱۱. نقش MikroTik

MikroTik سر دیگر تونل است و سه کار می‌کند:

1. **پایان دادن به تونل:** اینترفیس WireGuard/GRE/IPIP و آدرس `MIKROTIK_TUN_IP`.
2. **NAT و خروج:** masquerade روی اینترفیس WAN تا ترافیک با IP عمومی MikroTik خارج
   شود.
3. **مسیر برگشت و MSS:** مسیر به سرور از طریق تونل و در صورت نیاز کلمپ MSS.

اسکریپت RouterOS با `mt_render v6|v7` تولید و در `/etc/arta-v2ray-gateway/mikrotik/`
ذخیره می‌شود؛ فایل `.rsc` با مجوز `0600` نوشته می‌شود چون ممکن است PSK داشته باشد.
پیش از اجرا آن را مرور کنید: نسخهٔ RouterOS، نام اینترفیس‌ها و آدرس WAN باید با
روتر شما هم‌خوان باشد. WireGuard فقط روی RouterOS v7 (نسخهٔ 7.1 به بالا) پشتیبانی
می‌شود؛ برای روترهای v6 از GRE یا IPIP استفاده کنید.

## ۱۲. IPv4 و IPv6

- `TUN_IPV4_ENABLED=1` و `TUN_IPV6_ENABLED=0` پیش‌فرض‌اند؛ IPv6 باید صریحاً روشن و
  آدرس‌های `LINUX_TUN_IP6`/`MIKROTIK_TUN_IP6` (پیش‌فرض ULA `fd00:200:200::/64`)
  تنظیم شوند.
- `IPV6_ROUTE` با `auto|on|off` تعیین می‌کند مسیر IPv6 برای بسته‌های علامت‌خورده ساخته
  شود یا نه؛ `auto` فقط وقتی IPv6 سرور فعال و مسیرپذیر باشد.
- IPv6 در همان چارچوب سیاست‌محور و با همان fwmark مدیریت می‌شود و مسیر پیش‌فرض IPv6
  سیستم تغییر نمی‌کند.
- MikroTik باید IPv6 و NAT66/مسیر مناسب را پشتیبانی کند؛ در غیر این صورت IPv6 را
  خاموش نگه دارید.

## ۱۳. MTU و MSS

هر تونل سربار دارد: WireGuard حدود ۶۰ بایت روی IPv4، GRE حدود ۲۴ و IPIP حدود ۲۰
بایت. پس `TUN_MTU` کوچک‌تر از ۱۵۰۰ انتخاب می‌شود؛ پیش‌فرض `1420` است:

- `MSS_CLAMP` در زنجیرهٔ `post_mss` (hook خروجی postrouting) مقدار MSS را برای
  SYNهای خروجی به سمت تونل تنظیم می‌کند تا از قطعه‌قطعه‌شدن جلوگیری شود؛ هر دو کلید
  `MSS_CLAMP` و `FW_MSS_CLAMP` باید `1` باشند.
- `MSS_VALUE` باید از `TUN_MTU - 40` کمتر یا مساوی باشد؛ ۱۳۶۰ حاشیهٔ امن می‌دهد.
- اگر صفحه‌های بزرگ باز نمی‌شوند ولی پینگ کوچک کار می‌کند، `TUN_MTU` را کم کنید
  (مثلاً ۱۳۸۰) و دوباره تست کنید.
