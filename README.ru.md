<p align="center"><img src="docs/images/icon.png" width="88" alt="IPSurf"></p>

# IPSurf для iPhone

[English](README.md) · [ipsurf.org](https://ipsurf.org/) · [Mac](https://github.com/viktorvich/ipsurf-mac) · [Android](https://github.com/viktorvich/ipsurf-android) · [v1.0.5](https://github.com/viktorvich/ip-browser/releases/tag/v1.0.5)

Браузер на WebKit для iPhone. Можно сохранить один адрес для рабочих сайтов при переходе с Wi-Fi на мобильную сеть, а личные вкладки открыть в отдельном профиле.

[Установить из App Store](https://apps.apple.com/app/id6837805166) · iOS 18.4+ · [Изменения](CHANGELOG.md)

В этом репозитории опубликован код **1.0.5 (58)**. Версия в магазине зависит от статуса проверки Apple.

## Первый запуск

1. Выберите «У меня есть ключ или QR» либо установите сервер на собственный VPS с Debian или Ubuntu. Для установки подойдут пароль, ключ SSH Ed25519 или ECDSA либо ключ самого iPhone.
2. Выберите сервер для профиля. Дождитесь проверки выхода и откройте страницу.
3. Откройте проверку утечек в настройках. Сравните показанный адрес с адресом вашего сервера.

<p align="center">
  <img src="docs/images/ru/website.png" width="200" alt="Сайт, открытый через демонстрационный сервер">
  <img src="docs/images/ru/tabs.png" width="200" alt="Открытые вкладки одного профиля">
  <img src="docs/images/ru/install.png" width="200" alt="Установка на свой сервер">
  <img src="docs/images/ru/import.png" width="200" alt="Добавление сервера по ключу или QR-коду">
</p>

## Профиль и сервер

Профиль хранит вкладки, историю и данные сайтов. Один сервер можно использовать в нескольких профилях. Если сменить сервер в существующем профиле, входы останутся в нём, а сайты могут увидеть другой IP и страну. IPSurf предупредит о смене.

В профиле с сервером браузер проверяет адрес выхода до открытия страницы. Для собственного сервера доступны два варианта подключения — Hysteria 2 по UDP и XHTTP по TCP. Если один из них ведёт на другой адрес, IPSurf исключает его. Когда подходящего соединения нет, страница ждёт восстановления связи.

В профиле **«Напрямую»** сайты видят адрес обычного подключения устройства. Другие приложения продолжают пользоваться своими сетевыми настройками.

## Ключи и подписки

Можно добавить QR-код, ключ IPSurf или HTTPS-ссылку на подписку. При первом обращении без проверенного сервера приложение запрашивает согласие на прямое подключение. В этом случае поставщик увидит адрес вашей сети. Один документ обрабатывается в пределах 500 записей. Несколько способов подключения к одному серверу могут отображаться вместе.

Ключи и ссылки дают доступ к серверу. Храните их как пароль. Не прикладывайте их к сообщениям об ошибках.

## Что видно сайту

Проверка в приложении показывает IP и часовой пояс, доступные тестовой странице. Флаг страны отражает самый частый ответ служб геолокации при единственном лидере и как минимум двух совпадениях из трёх и более ответов. Мнение Google показано отдельно. Если источники указали только страну, браузер может выбрать пояс по умолчанию. В стране с несколькими поясами он может отличаться от расположения сервера. На iPhone внешние Worker и Service Worker могут видеть часовой пояс устройства. Версия 58 улучшает подключение к серверам с IPv4-адресом в сетях IPv6 с DNS64 и NAT64.

## Ваш сервер

Вместо установки из приложения можно использовать консоль VPS. Команда загружает тот же установщик, который встроен в версию 1.0.5 (58), проверяет его SHA-256 и запускает установку. Сначала ознакомьтесь с [изменениями на сервере](docs/SERVER.md).

```sh
curl --proto '=https' -fsSLo ipb.sh https://raw.githubusercontent.com/viktorvich/ip-browser/installer-522a9064d822/Server/install.sh && echo "522a9064d822e2c653435331e0258f2c64e4531cbb874d3b3b6c18a437f69a8e  ipb.sh" | sha256sum -c - && $(command -v sudo) bash ipb.sh install
```

В ветке `main` выполните проверку из каталога `Server/`. Для архива 1.0.5 используйте [контрольную сумму выпуска](https://github.com/viktorvich/ip-browser/blob/v1.0.5/README.ru.md#ваш-сервер).

```sh
echo "c01f90542059f71e3064b0fa80dba978a08a0c6cc7f3bb1b7727fc0d6c22710a  install.sh" | sha256sum -c -
```

[Architecture](docs/ARCHITECTURE.md) · [Privacy / Конфиденциальность](docs/PRIVACY.md) · [Testing](docs/TESTING.md) · [Connection limits](docs/LEAKS.md)

## Сборка из исходников

Нужны macOS с Xcode 26+, Go 1.27 и [XcodeGen](https://github.com/yonaskolb/XcodeGen). Сначала укажите в `project.yml` свою команду
(`DEVELOPMENT_TEAM`) и идентификатор (`PRODUCT_BUNDLE_IDENTIFIER`) — проект генерируется из него.

```sh
tools/build-libxray.sh     # Vendor/LibXray.xcframework из XTLS/libXray (gomobile, Go и go.sum закреплены)
xcodegen generate
tools/pin-packages.sh      # пакеты Swift ровно как в tools/Package.resolved
open IPBrowser.xcodeproj
```

`tools/ci.sh` делает то же, что CI: shellcheck серверных скриптов, сборку и модульные тесты в симуляторе. Вся жизнь сервера
проверяется в одноразовой виртуальной машине (`tools/vm-test.sh`), настоящие прогоны — лаб-крючками отладочной сборки:
[docs/TESTING.md](docs/TESTING.md).

## Участие

Issue и pull request приветствуются — сначала прочитайте [CONTRIBUTING.md](CONTRIBUTING.md). Уязвимости — через [SECURITY.md](SECURITY.md).

## Благодарности

IPSurf стоит на [Xray-core](https://github.com/XTLS/Xray-core) и [libXray](https://github.com/XTLS/libXray),
[Hysteria](https://github.com/apernet/hysteria), [Caddy](https://github.com/caddyserver/caddy), Apple
[SwiftNIO](https://github.com/apple/swift-nio), [SwiftNIO SSH](https://github.com/apple/swift-nio-ssh) и
[Swift Crypto](https://github.com/apple/swift-crypto). Их лицензии: [App/Resources/licenses.txt](App/Resources/licenses.txt).

## Лицензия

IPSurf — открытый проект с двойной лицензией:

1. **Open source:** [GNU Affero General Public License v3.0 или более поздняя](LICENSE) (AGPL-3.0-or-later). Любой может
   пользоваться, изучать, менять и делиться. Изменённую версию, которую вы даёте другим (как приложение или как сетевой
   сервис), нужно отдавать с полным исходным кодом под той же лицензией.
2. **Коммерческая:** отдельная лицензия для тех, кому AGPL не подходит, например для закрытого продукта. Напишите в
   [issues](https://github.com/viktorvich/ip-browser/issues).

Copyright © 2026 viktorvich. Название «IPSurf» и значок не входят ни в одну из лицензий: изменённой версии нужны своё имя
и свой значок. Версии, опубликованные до 21 ноября 2026 года, распространяются по лицензии MIT. Встроенные компоненты — под
своими лицензиями (MPL-2.0, MIT, Apache-2.0, BSD, LGPL-3.0 с исключением для статической сборки).
