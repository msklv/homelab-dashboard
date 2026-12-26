# homelab-dashboard

Нативный macOS-дашборд (Apple Silicon / ARM) для мониторинга Linux и macOS-серверов по SSH:
живые метрики, группы, цветные теги, светлая/тёмная тема, YAML-конфиг с hot-reload. **Ноль внешних зависимостей.**

A native macOS (Apple Silicon) SSH-based dashboard for monitoring your Linux and macOS servers:
live metrics, groups, colored tags, light/dark theme, and a YAML config with instant hot-reload.
**Zero external dependencies** — own YAML parser and test runner, system SSH/Ping only.

## Скриншот / Screenshot

![Dashboard](docs/screenshots/dashboard.png)

## Особенности / Features

- Live pull-мониторинг по SSH (на серверах ничего не устанавливается)
- Метрики: статус, ping, cores, RAM, диск (тип + объём), uptime, температура, CPU %, RAM %, сеть ↑/↓, диск I/O R/W
- Мониторинг GPU (по кнопке в карточке): загрузка ядра % и VRAM «занято/всего» на каждую GPU; опрашивается только пока панель раскрыта
- Бейджи: аплинк (100/1G/2.5G/10G) и тип диска (nvme/ssd/hdd)
- Сводка: Итого / Онлайн / Оффлайн
- Группы (секции) и цветные теги-фильтры; правый клик / drag-and-drop для группировки
- Светлая / тёмная тема (system | light | dark)
- YAML-конфиг с мгновенным hot-reload; контекстное удаление хоста; консоль действий/ошибок; кнопка терминала `›_`
- Только ARM (Apple Silicon), ноль внешних зависимостей

## Требования / Requirements

- macOS 13+
- Apple Silicon (arm64)
- `ssh` и `ping` из консоли; серверы авторизованы через `~/.ssh` (ключи / config)

## Сборка / Build

```sh
swift build            # debug build
swift run Check        # self-contained test runner (без XCTest)
swift build -c release # release build
```

### Проверки стабильности

`swift run Check` запускает в том числе опрос 100 виртуальных хостов, проверки
таймаутов и заполнения каналов вывода локальных процессов, восстановления статуса,
ошибок записи и перечитывания YAML во время опроса. Эти тесты входят в CI.
Для поиска гонок выполните `swift run --scratch-path .build/tsan --sanitize=thread Check`.

Дополнительный интеграционный тест проверяет системный OpenSSH и ControlMaster
при обрыве соединения, перезапуске сервера и наличии устаревшего сокета.

```sh
swift build --product Check
uv run scripts/check_controlmaster.py
```

Для этого теста нужен `uv`. Он устанавливает AsyncSSH в отдельное окружение.
Сервер слушает только `127.0.0.1`. Тест создаёт временные ключи, файл известных
хостов и сокеты, отключает SSH-агент и чтение пользовательского SSH-конфига.

## Запуск / Run

```sh
HOMELAB_CONFIG=/path/config.yaml .build/release/Dashboard
# по умолчанию (macOS): ~/Library/Application Support/homelab-dashboard/config.yaml
#  (fallback: ~/.config/homelab-dashboard/config.yaml)
```

## Конфигурация / Configuration

Пример: `config.example.yaml` (заглушки). Обязательны только `name` и `ssh`; ОС определяется
автоматически, метрики собираются все, недоступные — `N/A`. Реальные адреса — только в приватном
`config.yaml` (в `.gitignore`), в публичный репозиторий не попадают.

Поле `ssh` принимает `[user@]host`, `[user@]host:port` и IPv6 (с портом — `user@[2001:db8::1]:2222`).
Для имён хостов и алиасов разрешены латинские буквы, цифры, точка, дефис и подчёркивание.
В логине также допустимы `:` и `+`. Сложные подключения задайте через алиас в `~/.ssh/config`.
Быстрое добавление поддерживает и форму `ssh 'user:alias@host' -p PORT`.

Имя карточки задаётся префиксом `имя=address` (напр. `vm2=user@h:2222`); по умолчанию — host-часть адреса.
Уникальность хоста контролируется **по всей строке `ssh:`**; совпадающее имя при разных ssh не блокирует —
к нему авто-добавляется суффикс « 2», « 3»…

### SSH и сохранение конфигурации

По умолчанию `ssh_multiplexing: true`. Основной опрос и GPU-запросы используют одно
соединение OpenSSH (`ControlMaster=auto`, `ControlPersist=60s`). После паузы или выхода
из приложения соединение закрывается через 60 секунд простоя. Сокеты хранятся в
`/private/tmp/hld-<uid>` с правами каталога `0700`. Если каталог недоступен или имеет
небезопасные права, опрос идёт без переиспользования. Для отключения укажите
`ssh_multiplexing: false`. Кнопка Terminal использует обычные настройки пользователя.

Имена хостов и адреса `ssh` должны быть уникальны. При ошибке чтения исправьте файл
в редакторе. Приложение перечитает его автоматически. Для пустого списка используйте
`hosts: []`. При сохранении из интерфейса приложение заново формирует YAML из известных
полей. Предыдущая версия вместе с комментариями сохраняется рядом в `config.yaml.bak`.
Оба файла получают права `0600`. Не публикуйте резервную копию.

## Установка / Install

Релиз собран как `.app`-бандл (ad-hoc codesign). Если macOS пишет *«Apple не удалось
подтвердить, что файл не содержит вредоносного ПО»* — снимите quarantine-атрибут:

```sh
xattr -dr com.apple.quarantine /path/to/homelab-dashboard.app

```

## Лицензия / License

[MIT](LICENSE)
