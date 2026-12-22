<img src="docs/icon.png" width="128" alt="">

# DB Client

[![CI](https://github.com/4yvi/db-client/actions/workflows/ci.yml/badge.svg)](https://github.com/4yvi/db-client/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Бесплатный нативный клиент баз данных для macOS на SwiftUI с Liquid Glass. [English](README.md) | Русский

> Ранняя разработка. Сейчас работают SQLite, PostgreSQL, MySQL и MariaDB: в таблицах с первичным ключом можно править ячейки. Протоколы и аутентификация PostgreSQL и MySQL написаны самостоятельно и не проходили независимый аудит безопасности.

![Обзор базы](docs/screenshots/database.png)

## Возможности

- **SQLite**: файл на Mac или файл на сервере, читаемый вживую по SSH.
- **PostgreSQL**: напрямую или через SSH-туннель, SCRAM-SHA-256, TLS с проверкой сертификата.
- **MySQL и MariaDB**: напрямую или через SSH-туннель, `caching_sha2_password` и `mysql_native_password`, TLS с проверкой сертификата. Для правки нужен транзакционный движок вроде InnoDB: MyISAM не может отменить неудачное сохранение.
- Пошаговое добавление базы.
- Обзор таблиц с числом строк и размером, схема связей по внешним ключам.
- Консоль с подсветкой синтаксиса и краткой справкой.
- Правка ячеек: SQL показывается до выполнения, всё одной транзакцией.
- Экспорт в CSV и JSON.
- Подключения открываются только на чтение, пока запись не включена; боевые помечены меткой PROD.
- Таблицы: вкладки, страницы, сортировка, поиск по данным с фильтром строк, добавление и удаление строк с просмотром SQL, DDL, экспорт в CSV, JSON и SQL `INSERT`.
- Автодополнение в SQL-консоли: ключевые слова, таблицы, колонки и алиасы. Esc показывает подсказки, ↑↓ выбирают, ⇥ или ↩ вставляют.
- Пароли хранятся в Keychain. Без аккаунтов и аналитики.

В планах: ClickHouse, MongoDB, Redis.

| Правка ячеек | Проверка SQL |
| --- | --- |
| ![Edit](docs/screenshots/editing.png) | ![Review](docs/screenshots/review.png) |

Снимки экранов сделаны на выдуманных данных (`--demo`), где видны и ещё не поддерживаемые СУБД.

## Установка

Нужны macOS 26 или новее и Apple silicon. Релизов пока нет: соберите из исходников.

Приложение подписано ad-hoc (без платного Apple Developer ID). Если macOS блокирует скачанную сборку:

```sh
xattr -dr com.apple.quarantine /Applications/DBClient.app
```

## Серверы по SSH

Используется системный `ssh`. Адрес, порт, пользователь, файл ключа и его парольная фраза (или пароль) задаются в приложении; `~/.ssh/config` и ssh-агент тоже работают, но править что-то руками не нужно.

Для SQLite на сервере запросы выполняет `sqlite3` (3.37 или новее) на самом сервере. Ничего не копируется и не устанавливается, база открывается только на чтение.

## Сборка

Нужен Xcode 26 или новее.

```sh
swift build
swift test
scripts/package.sh      # dist/DBClient.app, .dmg, .zip
```

## Лицензия

[MIT](LICENSE). Сторонние компоненты: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
