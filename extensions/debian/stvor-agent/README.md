# stvor-agent

Обёртка пакета [stvor-agent](https://github.com/iamletenkov/stvor-agent) —
агента портала Stvor на машине. Агент забирает с портала метки `env` и `space`
узла Teleport и отдаёт их расширению `teleport` (`cream run teleport
set-managed`). Само расширение — тонкое: ставит `.deb` по версии и sha256 и
включает динамическую метку `stvor_agent`. Спека — stvor-agent §11.

<!-- catalog:facts -->
| | |
|---|---|
| ОС | Debian ≥ 12, Ubuntu ≥ 20.04 |
| Архитектура | amd64, arm64 |
| cream | ≥ 1.6.0 |
| Даёт | `stvor-agent` |
| Требует | — |
| Зависит от | — |
| Конфликтует с | — |
| Хуки | `install`, `upgrade`, `remove`, `apply` |
| Настройка на загрузке | — |
| Действия | `cream run stvor-agent status` |
| Живая машина | да |
<!-- /catalog:facts -->

## Что делает

| Хук | Что |
|---|---|
| `install` | выбирает версию и сумму (явные ключи или пин — пин только при первой установке), берёт `.deb` из источника, сверяет sha256, `dpkg -i`. Та же версия уже стоит — пропуск; пакет стоит, а версия не задана — ничего |
| `upgrade` | то же; `postinst` пакета перезапускает службу, если агент включён. Без явной версии при стоящем пакете — ничего |
| `remove` | `stvor-agent disable` (обе службы, токены, `state.json`), на живой машине — `systemctl stop` юнитов `stvor-agent` и `stvor-agent-telemetry`, `dpkg -r stvor-agent`, затем стираются `/etc/stvor-agent-telemetry` и `/var/lib/stvor-agent-telemetry` |
| `apply` | `systemctl --no-block try-restart stvor-agent.service` — служба перечитывает `/etc/cream/stvor-agent/config` |

| Действие | Что |
|---|---|
| `status` | здоровье: `stvor-agent status --json` с вердиктом — `{"schema":1,"healthy":…,"problems":[…],"agent":<документ агента>}`; код 0 — здоров, 1 — нет |

**Телеметрия (агент ≥ 4.1.0).** Пакет сам заводит пользователя `stvor-telemetry`
(`sysusers.d`, в `postinst`) и включает `stvor-agent-telemetry.service`; обёртка в
это не вмешивается — не маскирует юнит и пользователей не заводит. Служба стартует
только с токеном телеметрии, который получает служба меток. `cream remove`
останавливает оба юнита и стирает каталоги телеметрии: cream не сообщает хуку о
`--purge`, а после `disable` там только отпечаток и неотправленный буфер снятого
токена — то, что убрал бы `dpkg --purge`.

**Здоровье** (`cream run stvor-agent status`): здоров, если агент включён
(`enabled: true`), служба меток `active`, а при блоке `telemetry` (агент ≥ 4.1.0) —
служба телеметрии `active` и её токен `ok`. Иначе код 1, в `problems` — строки вида
`agent.enabled:false`, `agent.service:inactive`, `telemetry.service:failed`,
`telemetry.token:absent|rejected|no_access|corrupt`, `agent.not_installed`,
`agent.status_failed`. Сразу после `connect` токен телеметрии ещё `absent` —
это не здорово, пока служба меток его не получит.

Пин пакета — `files/pin.env` (версия и суммы по архитектурам из `SHA256SUMS`
релиза); его поднимает `tools/agent-bump.sh` по релизу stvor-agent.

**Платформа:** Debian ≥ 12, Ubuntu ≥ 20.04 (20.04 — ради Jetson Nano на L4T
R32). Агент — статический Go-бинарь, пакет зависит только от `cream`; юнит пакета
(`Type=exec`, `ProtectClock`, `ProtectKernelLogs`) требует systemd ≥ 245 — у focal 245.

Жёсткой зависимости от `teleport` нет (с 4.3.0): скрипт установки портала ставит
агент и делает enroll раньше `cream install teleport`. Метке нужен `teleport`
≥ 4.0.2 (версия интерфейса управляемых меток и контракта `command-labels.d`);
каталог везёт `teleport` 5.0.0.
cream кладёт drop-in и без установленного `teleport` (создаёт
`/etc/cream/teleport/command-labels.d`, правило Р11), а render `teleport`
подхватывает его при своей установке. `cream remove teleport` теперь не
отказывает: drop-in остаётся, метки нет, пока `teleport` не поставят снова.

**Метка `stvor_agent`.** Файл `files/stvor_agent.command-label` cream кладёт
в `/etc/cream/teleport/command-labels.d/stvor_agent` (поле `files`
манифеста): владелец — эта обёртка, `cream remove stvor-agent` его убирает.
Внутри одна строка `command=/usr/bin/stvor-agent version --label`. Teleport
раз в 5 минут исполняет команду и публикует вывод — версию агента, если он
включён, иначе пустую строку. cream кладёт файл до хука `install` (спека cream
§6.5), то есть раньше бинаря. Это не важно: render `teleport` оставляет в
конфиге команду, которой ещё нет, если она непосредственно в `/usr/bin`, `/usr/sbin`
или `/usr/local/bin` (контракт drop-in, [README `teleport`](../teleport/README.md);
`/usr/bin/stvor-agent` — туда), а проверяет её сам Teleport при запуске.
`teleport-apps.path` → `reload-apps` — одна сериализованная точка применения:
HUP новейшему процессу Teleport с подтверждением, restart только без живого
процесса. Хуки обёртки `teleport-apps.service` не запускают. До `join` юнит
ничего не делает (`ConditionPathExists=/etc/teleport.yaml`).

**Привязка к порталу — не настройка cream.** Хуки код и ключ не принимают и службу сами не
включают. Юнит `stvor-agent.service` включает **пакет** при установке
(`postinst`), но старт ждёт ключа робота: в юните `ConditionPathExists=/etc/stvor-agent/robot.key`,
и до привязки служба при загрузке тихо пропускается (`inactive`, не `failed`).
Ключ привязывает `stvor-agent connect` (агент ≥ 5.5.0: одноразовый код `stc_…` из карточки
робота на stdin; он же регистрирует узел Teleport и запускает службу) или `stvor-agent enroll`
(билет на stdin, узел уже в Teleport); `stvor-agent disable` (и хук `remove`) убирает ключ,
токены и `state.json`. Дочерние
процессы хуков (`curl`, `dpkg`, `stvor-agent`) получают своё минимальное
окружение (`PATH`, `LANG`, `DEBIAN_FRONTEND`).

## Параметры

<!-- catalog:params -->
| Ключ | Тип | Умолчание | Что задаёт |
|---|---|---|---|
| `STVOR_AGENT_VERSION` | строка `^[0-9]+\.[0-9]+\.[0-9]+$` | пусто | версия пакета агента; задаётся вместе с STVOR_AGENT_SHA256, пусто — пин каталога (files/pin.env), только при первой установке: пакет стоит — не трогается *(только при установке)* |
| `STVOR_AGENT_SHA256` | строка `^[0-9a-f]{64}$` | пусто | sha256 .deb архитектуры машины; задаётся вместе с STVOR_AGENT_VERSION *(только при установке)* |
| `STVOR_AGENT_MIRROR` | `str` | пусто | устарел (адрес с версией ломается на подъёме пина) — STVOR_AGENT_DIST; база зеркала, файл плоско <база>/stvor-agent_<версия>_<arch>.deb; пусто — база источника cream, нет и её — отказ *(только при установке)* |
| `STVOR_AGENT_DIST` | строка `^https://[A-Za-z0-9.:/-]+$` | пусто | раздача портала Stvor https://<домен>/dist: файл <DIST>/stvor-agent/v<версия>/stvor-agent_<версия>_<arch>.deb, версия — пары или пина; взаимоисключим с STVOR_AGENT_MIRROR; при STVOR_AGENT_DEB не используется; пусто — база и ключ источника cream (CREAM_SOURCE_DIST, CREAM_SOURCE_TOKEN) *(только при установке)* |
| `STVOR_AGENT_DEB` | `path` | пусто | локальный .deb (офлайн, абсолютный путь); главнее STVOR_AGENT_DIST и STVOR_AGENT_MIRROR (они тогда не используются) *(только при установке)* |
| `STVOR_AGENT_AUTH_FILE` | `path` | пусто | устарел (ключ — у источника cream, cream source add … --auth-file); файл с ключом зеркала (sbk_ сборщика для закрытого /dist портала, секрет сборки): Authorization: Bearer только к STVOR_AGENT_DIST или STVOR_AGENT_MIRROR, на stdin curl — не в argv и не на диске *(только при установке)* |
| `STVOR_AGENT_INTERVAL` | строка `^([6-9][0-9]\|[1-5][0-9]{2}\|600)$` | `60` | период опроса портала, секунды, 60–600 |
| `STVOR_AGENT_LOG_LEVEL` | `info` \| `debug` | `info` | уровень журнала службы |
| `STVOR_AGENT_NEIGHBORS_OFF` | строка `^(mdns\|lldp\|wifi\|all)(,(mdns\|lldp\|wifi\|all))*$` | пусто | локальный запрет источников соседей (агент ≥ 5.4.0): mdns, lldp, wifi, all через запятую; стоит над политикой портала; пусто — по политике |
<!-- /catalog:params -->

Параметры установки (`STVOR_AGENT_VERSION`, `_SHA256`, `_DIST`, `_MIRROR`, `_DEB`, `_AUTH_FILE`) —
только через `cream install`, `cream set` им отказывает. Повтор
`cream install stvor-agent` с новой версией и суммой перезапускает хук
`install` — так портал обновляет агента.

**Пин каталога — только для первой установки** (с 4.7.0, решение Stvor Р14). Когда пакет
уже стоит, его версию задаёт назначение портала: агент передаёт явную пару
`STVOR_AGENT_VERSION`/`STVOR_AGENT_SHA256` с локальным `STVOR_AGENT_DEB`. Пакет стоит, а версия
не задана (ни пары, ни `STVOR_AGENT_DEB`) — повторный `install` и `upgrade` расширения пин не
читают, ничего не качают, `dpkg` не зовут и службу не перезапускают: подъём каталога не
обгоняет и не откатывает назначенного агента. Одна раздача или зеркало без версии
(`STVOR_AGENT_DIST`, `STVOR_AGENT_MIRROR` — образ хранит параметры своей сборки в домене
cream) версии не называют и тоже ничего не меняют. Неполная пара — по-прежнему отказ.

- `STVOR_AGENT_DIST=https://<домен>/dist` — раздача портала Stvor: файл
  `<DIST>/stvor-agent/v<версия>/stvor-agent_<версия>_<arch>.deb`, версия — явной пары или
  пина каталога, поэтому подъём пина не требует нового адреса. Только https (и в
  редиректе), без userinfo, query и fragment — иначе отказ до сети.
- `STVOR_AGENT_MIRROR` — **устарел**, оставлен для совместимости: файл плоско
  `<база>/stvor-agent_<версия>_<arch>.deb`, база с версией ломается на каждом подъёме пина;
  при установке — предупреждение в журнале. Новым — `STVOR_AGENT_DIST`.
- `STVOR_AGENT_DIST` и `STVOR_AGENT_MIRROR` взаимоисключающие — оба сразу дают отказ.
  `STVOR_AGENT_DEB` главнее их обоих: локальный файл называет ровно то, что ставится (сумма
  сверяется), а раздача или зеркало рядом с ним не используются — строка в журнале, не отказ.
  cream хранит параметры установки в домене и отдаёт их каждому следующему хуку, поэтому
  `STVOR_AGENT_DIST` сборки образа приходит рядом с `.deb` назначения портала.
- Та же версия уже стоит — хук ничего не делает и наличие `STVOR_AGENT_DEB` не проверяет: в
  домене остаётся `.deb` прежнего назначения, которого давно нет на диске.
- **Ключ и база от источника cream** (cream ≥ 1.6.0). Расширение ставится из источника с базой
  раздачи (`cream source add stvor … --dist https://<домен>/dist --auth-file <файл>`), а
  `STVOR_AGENT_DEB`, `_DIST` и `_MIRROR` не заданы — `.deb` берётся с базы источника
  (`CREAM_SOURCE_DIST`): `<база>/stvor-agent/v<версия>/stvor-agent_<версия>_<arch>.deb`. Ключ
  источника (`CREAM_SOURCE_TOKEN`) уходит `Authorization: Bearer` на stdin curl (`-H @-`), только
  по https, и в редиректе; на другой хост при редиректе curl заголовок не передаёт. Ключа нет —
  скачивание без него, это не ошибка; 401/403 — отказ с причиной («ключ источника не принят» или
  «у источника нет ключа»), ключ в журнал не попадает. База не https, с учётными данными, запросом
  или фрагментом, ключ не того вида — отказ до сети. Без базы ключ не используется. Явные
  `STVOR_AGENT_DIST` и `STVOR_AGENT_MIRROR` главнее источника, и ключ источника туда не уходит.
- `STVOR_AGENT_AUTH_FILE` — **устарел** (ключ теперь у источника cream), оставлен для vmfile
  прежнего вида. Закрытый `/dist`: путь к файлу с ключом сборщика `sbk_` (секрет
  сборки, в bisquite — `RUN_COMMAND --mount=type=secret,id=stvor-dist …
  STVOR_AGENT_AUTH_FILE=/run/secrets/stvor-dist`). Ключ уходит только к раздаче (или зеркалу) как
  `Authorization: Bearer` на stdin curl (`-H @-`): ни в argv, ни в журнал, ни в файл на диске
  машины не попадает (удалённый файл остаётся в свободных блоках диска и в собранном
  образе); файла нет — предупреждение и скачивание без ключа.
- Версия и сумма обе пусты, пакета ещё нет — берутся из пина каталога `files/pin.env`
  (`STVOR_AGENT_PIN_VERSION`, `STVOR_AGENT_PIN_SHA256_AMD64`,
  `STVOR_AGENT_PIN_SHA256_ARM64`). Задана одна из двух — отказ: явная пара
  побеждает пин целиком и не добирается из него. Пин без версии или без суммы
  своей архитектуры — отказ до сети. Архитектура — `dpkg --print-architecture`: `amd64` или
  `arm64`.
- **Источника нет — отказ** (с 4.8.0). Нет ни `STVOR_AGENT_DEB`, `_DIST`, `_MIRROR`, ни базы
  источника cream — «источника нет» до сети, стоящий пакет не тронут. Запасного адреса у
  расширения нет: релиз GitHub — только явным `STVOR_AGENT_MIRROR`. Пакет стоит, а версия не
  задана или та же — источник не нужен: ничего не качается, код 0.

Настройки службы (`STVOR_AGENT_INTERVAL`, `STVOR_AGENT_LOG_LEVEL`, `STVOR_AGENT_NEIGHBORS_OFF`) лежат в
`/etc/cream/stvor-agent/config`; служба читает его как `EnvironmentFile`:

```sh
sudo cream set stvor-agent STVOR_AGENT_INTERVAL=120   # хук apply перезапускает службу
```

## Установка

На машине с подключённым каталогом ([как подключить](../../../docs/getting-started.md)):

```sh
sudo cream install --with-deps teleport TELEPORT_VERSION=18.10.0 TELEPORT_SHA256=<пин arch> TELEPORT_MIRROR=https://<домен>/dist/teleport
sudo cream install --with-deps stvor-agent STVOR_AGENT_VERSION=<v> STVOR_AGENT_SHA256=<пин arch> STVOR_AGENT_DIST=https://<домен>/dist
read -rs C && printf '%s' "$C" | sudo stvor-agent connect URL=https://<домен>; unset C
# офлайн: STVOR_AGENT_DEB=/путь/stvor-agent_<v>_<arch>.deb вместо раздачи
```

В образе bisquite (VMFILE) пакет ставится на сборке: юнит включён, но без ключа робота
служба не стартует; метка `stvor_agent` попадает в первый render `teleport`.
Код подключения — на первой загрузке: `printf '%s' '<код>' | stvor-agent connect
URL=https://<домен> WAIT=0` последней командой (код 75 — подключение идёт в фоне,
юнит `stvor-agent-connect` переживает перезагрузку); в образ код не кладётся, в фазе
сборки `connect` отказывает.

```dockerfile
# .deb с базы источника stvor и по его ключу (источник добавлен с --dist и --auth-file)
RUN_COMMAND --mount=type=secret,id=stvor-dist cream install stvor/stvor-agent
```

## Этапы

| Когда | Что происходит |
|---|---|
| сборка образа / `cream install` | drop-in метки (cream, до хука), `.deb` по пину или явной паре (с базы и по ключу источника cream, если явного источника нет), sha256, `dpkg -i`; на живой машине — reload меток |
| загрузка | служба `stvor-agent` стартует, только если есть ключ робота; незаконченный `connect` продолжает `stvor-agent-connect` |
| `cream set` (хук `apply`) | `try-restart` службы без ожидания |
| `cream upgrade` | без явной версии при стоящем пакете — ничего (пин — только для первой установки); с явной парой — новый `.deb`, `postinst` перезапускает включённую службу |
| `cream remove` | `stvor-agent disable`, стоп обоих юнитов, `dpkg -r`, каталоги телеметрии стёрты; drop-in метки снимает cream |

## Известные ограничения

- Код подключения и ключ робота cream не хранит и хуки их не принимают: привязать агента —
  только `stvor-agent connect` (или `enroll`) на машине.
- Пока стоит обёртка, `cream remove teleport` отказывает (67).

## Проверки

- **V** — `make cream-validate`, `tools/lint-hooks.sh`, `make check-names`.
- **H** — `tests/test-stvor-agent.sh` (его зовёт `tools/check.sh`): манифест, пин,
  выбор источника, отказ без источника до сети, сверка суммы, отказ при неполном пине, явные версия и сумма
  побеждают пин, база и ключ источника cream (401/403, без ключа, без базы, ключ не в
  выводе, argv и окружении детей), `.deb` главнее раздачи из домена, пин — только при первой установке (стоящий пакет без явной версии
  `install`/`upgrade` не трогают, назначение с парой и `.deb` ставится), reload меток после `dpkg -i` (не в фазе build), токен не попадает в argv и окружение `curl`/`dpkg`/
  `stvor-agent`, хуки `remove` (оба юнита, каталоги телеметрии) и `apply`, действие
  `status` (блок `telemetry`, агент до 4.1.0, не включён, нет пакета, не JSON). При `CREAM_DEB=<.deb>` (или кеше пина
  `tools/cream-pin.env`) и docker — ещё прогон настоящим cream в `debian:12`:
  drop-in на месте после `install`, убран `remove`.
- **L** — `make test-live EXT=stvor-agent ARGS="--param STVOR_AGENT_MIRROR=<база с .deb пина>"`
  (`tests/live.env`: поверх `teleport`; `debian-12`, `ubuntu-20.04`, `ubuntu-24.04`); без
  источника хук отказывает. В CI `.deb` отдаёт локальное зеркало (`.github/workflows/live.yml`).
