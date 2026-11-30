# Privacy policy / Политика конфиденциальности

The same text is inside the app: Settings → Privacy policy.

IPSurf — Privacy Policy

IPSurf has no accounts, no analytics, no advertising and no servers of its developer in the path of your browsing.

What the app stores, on your device only: the servers you add (address, keys), each profile's website data (cookies, storage), history, favorites, tabs, the connection log and settings. Keys are kept in the iOS Keychain of this device only. Website data, history, favorites, tabs and the connection log are excluded from iCloud and computer backups; settings (search engine, switches) may be backed up by iOS.

Where your traffic goes: websites, their name lookups and downloads go only to the server you configured — your own server, or a server whose owner gave you a key. That server's owner can see which websites you connect to (not the content of HTTPS pages). The developer of IPSurf receives nothing.

When you install a server: the app connects to the address you entered over SSH, uses your password once to install the software and adds its own key for managing that server later. The password is not stored.

What the app checks: when connecting, after network changes, during periodic checks and after a connection stops responding, the app asks three public HTTPS address services (checkip.amazonaws.com, api.ipify.org, ipv4.icanhazip.com) concurrently through each connection kind of your server. They see its exit address. The app needs two matching answers to confirm an exit and can repeat a check after an inconclusive result. Apart from these services and the time-zone lookups below, the app contacts no service in the background.

Time zone: the first time a server's address is seen, the app asks a public service (ipapi.co, or ipwho.is, or api.ip.sb) through your server which country and time zone that address is in, and keeps the answer on the phone (the country names the profile). Websites then see the server's time zone instead of the phone's (Settings → Server's time zone turns this off). The phone's own clock does not change. Websites do not get your location: the app never asks iOS for it.

Not routed through your server: system services of iOS itself (Apple software updates, certificate status checks, Apple's content lists) use your normal network.

Camera: used only to scan an access QR code, the image is not saved. Photos: an image you attach on a website — from Photos or from Files — is re-encoded without location and camera data; other files go as they are.

Delete everything: delete the app, or remove a server in Servers and clear website data in Settings.

---

IPSurf — политика конфиденциальности

У IPSurf нет аккаунтов, аналитики, рекламы и серверов разработчика на пути ваших страниц.

Что хранит приложение, только на вашем устройстве: добавленные серверы (адрес, ключи), данные сайтов каждого профиля (cookies, хранилище), историю, избранное, вкладки, журнал подключения и настройки. Ключи лежат в Связке ключей iOS только этого устройства. Данные сайтов, история, избранное, вкладки и журнал исключены из резервных копий iCloud и компьютера; настройки (поисковик, переключатели) iOS может сохранить в копии.

Куда идёт трафик: сайты, поиск их адресов и загрузки идут только на настроенный вами сервер — ваш собственный или сервер, владелец которого дал вам ключ. Владелец сервера может видеть, к каким сайтам вы подключаетесь (не содержимое HTTPS-страниц). Разработчик IPSurf не получает ничего.

Когда вы ставите сервер: приложение подключается по SSH к указанному адресу, один раз использует пароль для установки и добавляет свой ключ, чтобы потом управлять сервером. Пароль не сохраняется.

Что проверяет приложение: при подключении, после смены сети, периодически и при сбое соединения приложение одновременно обращается к трём публичным службам проверки адреса по HTTPS (checkip.amazonaws.com, api.ipify.org, ipv4.icanhazip.com) через каждый вид подключения вашего сервера. Службы видят его адрес выхода. Для подтверждения нужны два совпавших ответа. Если проверка не дала результата, приложение может повторить её. В фоне приложение обращается к этим службам и к службам часового пояса, описанным ниже.

Часовой пояс: когда адрес сервера встречается впервые, приложение через ваш сервер спрашивает у публичной службы (ipapi.co, ipwho.is или api.ip.sb), в какой стране и каком часовом поясе этот адрес, и хранит ответ на телефоне (страна — для названия профиля). Сайты видят пояс сервера, а не телефона (выключается в «Настройки → Время как у сервера»). Часы самого телефона не меняются. Геопозицию сайты не получают: приложение никогда не спрашивает её у iOS.

Не через ваш сервер: системные службы самой iOS (обновления Apple, проверка статуса сертификатов, списки Apple) ходят обычной сетью.

Камера — только чтобы считать QR-код ключа, снимок не сохраняется. Изображение, которое вы прикрепляете на сайте — из «Фото» или из «Файлов», — пересохраняется без геопозиции и данных камеры; другие файлы уходят как есть.

Удалить всё: удалите приложение или удалите сервер в «Серверах» и очистите данные сайтов в «Настройках».
