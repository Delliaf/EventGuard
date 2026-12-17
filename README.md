# EventGuard v0.4.0-a17 (Android 14–17 candidate, KernelSU / APatch / Magisk, manual start)

Адаптированная версия EventGuard для работы с UID-уровнем AppOps (`FINE_LOCATION` и `COARSE_LOCATION` = `ignore`) без подмены координат, без изменения Runtime Permissions и без отключения SELinux.

По умолчанию включён **ручной старт** (`autostart=false`), а сборка и базовые автотесты выполняются автоматически в **GitHub Actions**.

## Структура репозитория

- `current/` — файлы модуля (`module.prop`, `customize.sh`, `service.sh`, `action.sh`, `control.sh`, `uninstall.sh`, `bin/`, `config/`, `source/EventGuard.java`, `skip_mount`).
- `build/` — копия `EventGuard.java`, локальный скрипт сборки `build_in_termux.sh` и read-only диагностика `probe_root.sh`.
- `tests/` — валидация репозитория (`validate_repo.sh`), JVM-тесты CLI/валидаторов (`validate_java_cli.sh`) и упаковщик модуля (`package_module.py`).
- `.github/workflows/ci-build.yml` — автотесты, компиляция Java 8 bytecode, сборка `classes.dex` через `d8`, упаковка `guard.jar` + устанавливаемого ZIP и публикация релизов по тегу `v*`.

## Автотесты и автосборка (GitHub Actions)

1. При каждом `push` в `main` / `master` или Pull Request запускаются:
   - проверка LF-окончаний строк, синхронности `EventGuard.java`, конфигов (`packages.txt`, `settings.properties`, `logging.conf`, `module.prop`) и синтаксиса `sh -n`;
   - статический анализ `shellcheck`;
   - компиляция `EventGuard.java` (`javac --release 8`);
   - запуск встроенного `--selftest`, `--dump-api` и негативных проверок конфигурации на JVM;
   - сборка `guard.jar`, `guard.jar.sha256` и готового ZIP-модуля `EventGuard-v0.4.0-a17.zip` (доступен во вкладке **Actions -> последний запуск -> Artifacts**).
2. При отправке тега вида `v0.4.0` GitHub Actions автоматически создаёт **Release** с готовым ZIP-модулем, `guard.jar`, `guard.jar.sha256` и `BUILD_INFO.txt`.

> **Важно:** GitHub Actions проверяет сборку, конфиги и чистую Java-логику. Реальное взаимодействие с Binder (`IAppOpsService`), формат вывода `cmd appops`, SELinux-контекст KernelSU и заморозку процессов в ColorOS 17 необходимо проверять на самом телефоне.

## Проверка и ручной запуск на Android 17 + KernelSU

1. Скачайте готовый ZIP-модуль из **Actions (Artifacts)** или **Releases** и установите в KernelSU Manager (либо соберите локально в Termux: `pkg install openjdk-17 d8 zip && sh build/build_in_termux.sh`).
2. Сначала запустите read-only диагностику:
   ```sh
   su -c 'sh /путь/к/build/probe_root.sh'
   ```
   Проверьте `SELFTEST_OK`, `BINDER_CONNECTED`, `PREFLIGHT ... direct=[...] shell=[...]` и `BACKEND_SELECTED`.
3. Ручное управление (при `autostart=false` модуль не стартует при загрузке):
   - Кнопка **Action** в KernelSU Manager (`action_mode=apply` или `toggle` в `/data/adb/eventguard_v03/settings.properties`).
   - Из Termux / ADB:
     ```sh
     su -c 'sh /data/adb/modules/eventguard_v03/control.sh apply'
     su -c 'sh /data/adb/modules/eventguard_v03/control.sh apply --ignore-disable'
     su -c 'sh /data/adb/modules/eventguard_v03/control.sh status'
     su -c 'sh /data/adb/modules/eventguard_v03/control.sh logs'
     su -c 'sh /data/adb/modules/eventguard_v03/control.sh stop'
     ```

## Заметки

- `id=eventguard_v03` оставлен для совместимости путей `/data/adb/eventguard_v03`.
- Окончания строк во всех скриптах и конфигах закреплены в **LF** через `.gitattributes`.
- `guard.jar` и `dist/` исключены из Git через `.gitignore`, чтобы бинарные сборки хранились только в Artifacts / Releases.
