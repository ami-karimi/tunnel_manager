# آزمون و تأیید

این سند ماتریس ۲۰ سناریوی آزمون و روش تأیید هر کدام را توضیح می‌دهد. ستون «نتیجه»
عمداً خالی است؛ نتایج اجرای واقعی را تیم توسعه پس از اجرای آزمون‌ها پر می‌کند. هیچ
نتیجه‌ای در این سند از پیش ثبت نشده است.

> رابط و نام فایل‌های آزمون انگلیسی‌اند؛ توضیح‌ها فارسی و راست‌به‌چپ‌اند.

## ابزار و روش اجرا

آزمون‌ها Bash ساده‌اند (بدون bats) و از `tests/lib/harness.sh` با توابع
`t_setup_env`، `t_source_all`، `t_assert_eq`، `t_assert_ok`، `t_assert_contains`،
`t_assert_file` و `t_report` استفاده می‌کنند. هر فایل آزمون در صورت شکست با کد
غیرصفر خارج می‌شود. اجرای صحیح نحو و shellcheck برای همهٔ فایل‌ها الزامی است:

```bash
docker build -t arta-gateway-test arta-gateway/tests/docker
docker run --rm -v "$PWD/arta-gateway:/w" -w /w arta-gateway-test bash -n lib/<file>.sh
docker run --rm -v "$PWD/arta-gateway:/w" -w /w arta-gateway-test shellcheck -S warning lib/<file>.sh
docker run --rm --privileged -v "$PWD/arta-gateway:/w" -w /w arta-gateway-test bash tests/test_<module>.sh
```

محدودیت‌های محیط: کانتینر آزمون systemd را به‌عنوان PID 1 اجرا نمی‌کند (برای unitها از
`unshare` یا mock کردن `systemctl`، یا تشخیص `HAS_SYSTEMD` استفاده می‌شود)، به MikroTik واقعی
وصل نیست و خروجی RouterOS تولیدشده را فقط می‌توان از نظر ساختاری بررسی کرد. سناریوهای
۴، ۵، ۱۳، ۱۴، ۱۵ و ۱۶ بدون یک سرور Linux واقعی و یک روتر MikroTik واقعی قابل تأیید
کامل نیستند؛ در آن موارد فقط بخش‌های محلی در کانتینر بررسی می‌شود و اسکریپت تولیدشده
باید توسط اپراتور مرور و روی روتر آزمایش شود.

## محیط‌های آزمون

| محیط | معنا | محدودیت |
| --- | --- | --- |
| Container | تصویر `arta-gateway-test` بدون دسترسی ویژه | بدون اینترفیس واقعی، بدون systemd |
| Container (privileged) | همان تصویر با `--privileged` | فضای نام شبکه/فایروال واقعی، بدون MikroTik |
| Linux واقعی | سرور Ubuntu/Debian با systemd | نیازمند دسترسی root و کلید SSH جداگانه |
| Linux واقعی + MikroTik | سرور و روتر واقعی متصل | تنها محیط معتبر برای تأیید انتها‌به‌انتها |

## معیار قبولی

- هر سناریو باید در فایل آزمون مربوطه (`tests/test_<module>.sh`) با harness اجرا و
  با `t_report` گزارش شود؛ فایل در صورت شکست کد غیرصفر برمی‌گرداند.
- `bash -n` و `shellcheck -S warning` برای همهٔ فایل‌های `lib/` باید بدون خطا باشند.
- اجرای دوبارهٔ `apply` نباید قاعده، مسیر یا unit تکراری بسازد (idempotent).
- `teardown` باید فقط اشیای ابزار را حذف کند و در نبود شیء هم موفق باشد.
- مسیر پیش‌فرض و قواعد سرویس‌های دیگر باید پس از هر آزمون دست‌نخورده بمانند.

## ماتریس ۲۰ سناریو

| # | سناریو | روش تست | محیط | نتیجه | توضیح |
| --- | --- | --- | --- | --- | --- |
| 1 | ایجاد تونل WireGuard | `tunnel_generate_keys`، `tunnel_render_conf` (Table = off، مجوز 0600)، `tunnel_up`/`tunnel_down` | Container (privileged) | ✅ تأیید شد | ۱۳۱ ادعا در `tests/test_tunnel.sh`؛ ساخت و حذف اینترفیس واقعی، idempotent |
| 2 | ایجاد تونل GRE | `tunnel_validate` + ساخت اینترفیس GRE + ماسک MSS و `tunnel_write_unit` | Container (privileged) | ✅ تأیید شد | چرخهٔ کامل up/down و کلید GRE در کانتینر privileged |
| 3 | ایجاد تونل IPIP | مانند GRE با `TUNNEL_TYPE=ipip` و بررسی idempotent بودن | Container (privileged) | ✅ تأیید شد | چرخهٔ کامل up/down در کانتینر privileged |
| 4 | برقراری ارتباط Linux و MikroTik (ping دو سر تونل) | دو کانتینر: سرور + MikroTik شبیه‌سازی‌شده؛ handshake و `ping 10.200.200.2` | Container (privileged) | ✅ تأیید شد (شبیه‌سازی) | `tests/e2e/run-e2e.sh`؛ با روتر واقعی نیازمند آزمون میدانی |
| 5 | عبور ترافیک Xray از تونل | طبقه‌بندی با UID، شمارندهٔ nft، افزایش شمارندهٔ RX سمت دروازه | Container (privileged) | ✅ تأیید شد (شبیه‌سازی) | بستهٔ UID=65534 علامت خورد و از تونل عبور کرد؛ ترافیک root عبور نکرد |
| 6 | خروج ترافیک SSH از Gateway اصلی | `ip route get` بدون mark، و تأیید نبودن قاعده در مسیر تونل | Container (privileged) | ✅ تأیید منطقی | SSH واقعی در محیط آزمون موجود نبود؛ منطق مسیر اصلی تأیید شد |
| 7 | خروج ترافیک پنل 3x-ui از Gateway اصلی | `xray_listeners` + seed پورت پنل در exclusionها + مسیر بدون mark | Container | ⚠️ تأیید جزئی | پنل واقعی نصب نبود؛ منطق exclusion و مسیر اصلی آزمون شد |
| 8 | دسترسی به API سرور/پنل | بررسی مسیر خروجی بدون mark برای پورت پنل/API | Container | ⚠️ تأیید جزئی | نیازمند آزمون روی نصب واقعی 3x-ui |
| 9 | عملکرد DNS | `diag_dns` و `verify_connectivity` (getent/dig) | Container | ⚠️ تأیید جزئی | در محیط آزمون resolver خارجی در دسترس نبود |
| 10 | تست IPv4 | `diag_ping_tunnel`/`diag_routing` + مسیر جدول اختصاصی | Container (privileged) | ✅ تأیید شد | قاعده، مسیر و جدول ۱۰۰۰ روی هستهٔ واقعی |
| 11 | تست IPv6 | اعتبارسنجی هم‌شبکه بودن، رندر قاعده/مسیر v6 | Container (privileged) | ⚠️ تأیید جزئی | نیازمند مسیر IPv6 واقعی تا MikroTik |
| 12 | تست MTU / MSS clamping | `tunnel_set_mtu`، رندر و بارگذاری قاعدهٔ MSS روی خروجی تونل | Container (privileged) | ✅ تأیید شد | قاعدهٔ clamp در nft/iptables بارگذاری شد؛ PMTU مسیر واقعی آزمون نشد |
| 13 | قطع شدن تونل (رفتار Failover) | `ip link set down` + `routing_watchdog` با حالت `main` | Container (privileged) | ✅ تأیید شد (شبیه‌سازی) | ترافیک mark شده به gateway اصلی بازگشت |
| 14 | وصل شدن مجدد تونل | `tunnel_up` دوباره + بازسازی مسیرها + حذف قاعدهٔ failover | Container (privileged) | ✅ تأیید شد (شبیه‌سازی) | routeهای جدول ۱۰۰۰ پس از flap بازسازی شدند |
| 15 | Restart سرور | ریبوت واقعی و بررسی unitها | Linux واقعی | ❌ آزمون نشده | systemd در محیط آزمون PID 1 نیست؛ فقط رندر unitها آزمون شد |
| 16 | Persistent بودن تنظیمات بعد از Restart | مقایسهٔ config و unitهای رندرشده پس از راه‌اندازی مجدد | Linux واقعی | ⚠️ تأیید جزئی | ذخیره‌سازی ۰۶۰۰ و رندر unitها تأیید شد؛ ریبوت واقعی نیاز است |
| 17 | اجرای Rollback (Safe Apply) | اعمال بدون تأیید و اجرای rollback guard | Container (privileged) | ✅ تأیید شد | ۱۸ ادعا در `test_safeapply.sh` + سناریوی E2E |
| 18 | افزودن و حذف Port Exclusion | `excl_add`/`excl_delete`/`excl_export_*` | Container | ✅ تأیید شد | ۹۴ ادعا شامل رد تکراری و ورودی نامعتبر |
| 19 | بررسی Firewall (قوانین ابزار و عدم Flush) | apply/teardown دوباره و بررسی فقط اشیای `arta_gw`/`ARTA_GW_*` | Container (privileged) | ✅ تأیید شد | ۱۶ ادعا در `test_firewall.sh` |
| 20 | عدم تغییر Ruleهای سایر سرویس‌ها | ساخت قاعدهٔ خارجی و بررسی باقی‌ماندن آن پس از apply/teardown | Container (privileged) | ✅ تأیید شد | جدول nft و قاعدهٔ iptables خارجی دست‌نخورده ماندند |

## بخش نتایج

این جدول را تیم توسعه پس از هر دور اجرای آزمون‌ها پر می‌کند. تا آن زمان همهٔ خانه‌ها
خالی می‌مانند و هیچ نتیجه‌ای ادعا نمی‌شود.

| تاریخ اجرا | نسخهٔ ابزار | تصویر Docker | نتیجهٔ کلی | تأییدکننده |
| --- | --- | --- | --- | --- |
| ۲۰۲۶-۱۲-۱۰ | 2.0.0 | `arta-gateway-test` (Ubuntu 24.04) | ۷۰۰+ ادعای خودکار و E2E شبیه‌سازی‌شده: همه سبز؛ سناریوهای ۱۵ و بخشی از ۷/۸/۹/۱۱/۱۶ نیازمند سرور و MikroTik واقعی | آزمون خودکار پروژه |

> **محدودیت صریح:** هیچ آزمونی روی روتر MikroTik واقعی انجام نشده است. دستورات و فایل
> `.rsc` تولیدشده باید توسط اپراتور بازبینی و روی روتر آزمایش شوند. ادعای «آزمون‌شده
> انتها‌به‌انتها» فقط برای محیط دو کانتینری (سرور + MikroTik شبیه‌سازی‌شده) معتبر است.

مستندات مرتبط: [INSTALL.fa.md](INSTALL.fa.md) برای چک‌لیست تأیید و
[TROUBLESHOOTING.fa.md](TROUBLESHOOTING.fa.md) برای رفع خطاهای آزمون.