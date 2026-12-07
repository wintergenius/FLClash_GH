
---

**Скачать (Windows x64):**

| Файл | Что это |
|---|---|
| [FlClashGH-VERSION-windows-amd64-setup.exe](https://github.com/wintergenius/FLClash_GH/releases/download/TAG/FlClashGH-VERSION-windows-amd64-setup.exe) | установщик, ставится с правами администратора и сразу регистрирует службу Helper |
| [FlClashGH-VERSION-windows-amd64-portable.zip](https://github.com/wintergenius/FLClash_GH/releases/download/TAG/FlClashGH-VERSION-windows-amd64-portable.zip) | portable, распаковать в любую папку |
| [FlClashGH-VERSION-SHA256SUMS](https://github.com/wintergenius/FLClash_GH/releases/download/TAG/FlClashGH-VERSION-SHA256SUMS) | контрольные суммы всех файлов релиза |

**Скачать (Android):**

| Файл | Что это |
|---|---|
| [FlClashGH-VERSION-android-arm64.apk](https://github.com/wintergenius/FLClash_GH/releases/download/TAG/FlClashGH-VERSION-android-arm64.apk) | большинство телефонов 2017+ (64-бит ARM) |
| [FlClashGH-VERSION-android-armv7.apk](https://github.com/wintergenius/FLClash_GH/releases/download/TAG/FlClashGH-VERSION-android-armv7.apk) | старые 32-битные телефоны |
| [FlClashGH-VERSION-android-amd64.apk](https://github.com/wintergenius/FLClash_GH/releases/download/TAG/FlClashGH-VERSION-android-amd64.apk) | эмуляторы и ПК на Android |

**Установка на Android.** Разрешить установку из этого источника (браузер или файловый менеджер), открыть APK. Сборка подписана нашим ключом и использует тот же идентификатор пакета, что оригинальный FlClash, поэтому поверх оригинала не встанет: сначала удалить FlClash из магазина, затем поставить эту сборку и заново добавить профиль. Обновления между версиями FlClash GH ставятся поверх.

**SmartScreen.** Сборка не подписана сертификатом, поэтому при первом запуске Windows покажет «Система Windows защитила ваш компьютер». Нажмите «Подробнее» → «Выполнить в любом случае». Перед этим можно сверить SHA256 файла с `FlClashGH-VERSION-SHA256SUMS` из этого релиза: `certutil -hashfile <файл> SHA256`.

**Раздельное туннелирование.** На **Android** исключения для российских банков, Госуслуг, операторов, маркетплейсов и сервисов уже включены из коробки автоматически (они ходят напрямую с вашего домашнего/мобильного IP и не видят IP VPN-нод, а браузеры остаются в VPN); список можно изменить в «Инструменты → Доступ приложений». На **Windows** режим TUN включён из коробки, а установщик регистрирует службу Helper при установке без повторного UAC при запуске и обновлении; списки приложений настраиваются в «Инструменты → Приложения через VPN» и применяются на горячую кнопкой «Сохранить».

Исходный код форка: https://github.com/wintergenius/FLClash_GH (GPL-3.0, на базе [FlClash](https://github.com/chen08209/FlClash)).
