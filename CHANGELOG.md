# Changelog

## 1.0.0

Первый публичный релиз (переработка закрытого Build-Win11.ps1).

- Добавлена Linux-версия `winforge.sh` (wimlib + hivex + xorriso, экспериментальная), общие профили
- Добавлен `start.bat` для запуска на Windows с правами администратора
- Поддержка Windows 10 Pro и Windows 11, автоопределение по номеру сборки образа
- Профили в JSON (`extreme`, `balanced`, `light`) с наследованием (`extends`)
- Автомонтирование ISO по пути к файлу, проверка SHA256 (`-VerifyHash`)
- Параметры командной строки и режим `-Unattended`
- `-KeepApps` / `-RemoveApps`, удаление компонентов Windows (IE, WordPad и др.)
- Новые твики: BitLocker auto-encryption, быстрое выключение, ускорение запуска, расширения файлов, тёмная тема, NumLock, StickyKeys и др.
- Отложенные обновления Windows (`deferFeatureDays`, `deferQualityDays`)
- Регион и часовой пояс в `autounattend.xml` (`-Locale`, `-TimeZone`)
- Службы отключаются только если существуют
- Прогресс-бар, лог, отчёт `.report.md`, файл `.sha256`
- Сборка ISO в ASCII-пути с выводом ошибок oscdimg, режим `-Cleanup`
- Исправлено: затирание переменной `$S` циклом `foreach ($s ...)`, падение `takeown /r` на файлах
