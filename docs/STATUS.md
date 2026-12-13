# Статус cream-extensions

**Фаза:** каталог под cream 1.3.0 и bisquite 3 по плану cream
`docs/plans/2026-10-21-bisquite-bundled-cream.md` (репозиторий cream): Task 28 — корень
`extensions/openwrt` (`amneziawg`, `podkop`, `luci-apps`), следующий минор каталога.

## Сделано
- nuc-display настраивает панель DSI-1, датчик и Goodix при сборке Ubuntu 24.04 для NUC.
- 55 расширений (из них 4 библиотеки) — cream/v1, из них 5 семейства `openwrt` (`make test-openwrt`
  на корневой ФС openwrt-builder v0.3.1, CI-job `test-openwrt`); 14 с `every_boot` (`amneziawg` — стадия
  `system` после `S47wrt.cloudinit`, восстанавливает стёртый интерфейс) и `cream: ">=1.2.0"`;
  `cream check` по каталогу и правило `every-boot` ошибкой — в CI.
- Документация по задачам: README с таблицей расширений, [первые шаги](getting-started.md),
  `guides/`, `reference/`, `history/`; README каждого расширения — по
  [шаблону](reference/extension-readme.md). Таблицы из манифестов строит
  `tools/catalog-docs.sh`, CI проверяет их и ссылки (`tools/check-links.sh`).

- Общее ядро Teleport `lib/teleport-core.sh` (план cream `2026-10-22-openwrt-robots.md`, Task 2):
  `debian/teleport` 4.2.0 — слой systemd без смены поведения; `openwrt/teleport-openwrt` 1.0.0 —
  слой procd и набор `openwrt-<arch>` (glibc рядом); staged-дерево `tools/stage-catalog.sh`.
- `openwrt/stvor-agent-openwrt` 1.0.0 (тот же план, Task 6): агент из tar.gz `stvor-agent_<v>_linux_<arch>.tar.gz`
  (бинарь и init-скрипты procd выпуска агента), пользователь `stvor-telemetry`, `keep.d` — только
  `/opt/stvor-agent/`; пин tar.gz пуст до выпуска агента с ним (Task 7), `tools/agent-bump.sh` поднимает оба пина.
- OpenWrt-робот переживает `sysupgrade` тем же узлом (решение владельца 2026-10-23, Р4):
  `teleport-openwrt` 1.0.1 и `stvor-agent-openwrt` 1.1.2 — `keep.d` с идентичностью, флагом,
  доменами и токенами; права после восстановления чинят `install`/`configure`; L-сценарий
  `sysupgrade -b` → свежий образ → повторная установка. Службу восстановления кладёт Stvor.
- Удалённый стол на готовом столе машины (план
  [2026-11-12-existing-desktop](plans/2026-11-12-existing-desktop.md), выпуск v5.26.0): `existing-desktop`
  1.0.1 — стол и DM не из cream как `x11-server`/`display-manager`/`desktop-session`; `selkies` 7.0.1,
  `x11vnc` 6.0.1 находят сеанс пользователя через `lib/x-session.sh` (logind `Display`, свой Xorg —
  lock-файл или его слушающие сокеты, authority GDM/LightDM/SDDM). Ручная приёмка P1–P7 —
  [runbook 05](runbooks/05_existing-desktop-acceptance.md); сборка в образе — workflow
  `build-graphical.yml` в PR (`tools/build-graphical.sh`, appliance libguestfs на slirp, П31).
- Гейт версий не требует подъёма за правку одного `tests/` расширения — то же исключение, что у снимка.

## Дальше
1. Bisquite 3.0.0 (Task 24–26 плана cream): примеры VMFILE на `RUN_COMMAND cream install`.
2. OpenWrt: несколько пиров у `amneziawg`, `AMNEZIAWG_I1`–`I5`; живая проверка на Raspberry Pi.
3. Бэклог после 5.0.0 — раздел «Бэклог после 5.0.0» плана
   [2026-10-19-cream-v1-migration](plans/2026-10-19-cream-v1-migration.md).
4. Разгрести предупреждения shellcheck вне расширений (планка `make lint` — error).
5. Хвост existing-desktop: #139 (привязка к Xorg для жёсткого `:N`, остаток П26).
6. #144: kiosk 5.0.0 уступает канал wallpaper 3.0.4, URL — локальная страница; повтор P7
   пройден (runbook 05). #156: wallpaper 3.1.0 — отдельный XDG-слой и обратимые личные
   wallpaper-свойства по явному флагу; desktop 2.0.1 — автологин Xubuntu без локального
   конфига. H и make ci пройдены; 4 DE × 4 сценария и экраны подтверждены (runbook 05,
   #156), ВМ 990002–990005 удалены с --purge; черновой PR #157, не слит.

## Ждут живой проверки (P: платы и bisquite)
V и H пройдены у всех; живой проверки на железе или в сборке ещё не было.
- Сборка образа через bisquite (после плана bisquite; владелец): `cloud-growroot`,
  `nocloud-cidata`, `l4t-kernel-kvm`.
- Плата Jetson вручную по README (владелец): `jetson-stats`, `cuda-toolkit`, `tensorrt`,
  `l4t-gstreamer`, `l4t-opencv`, `l4t-pytorch`, `l4t-tensorflow`, `l4t-board-fdt`,
  `l4t-boot-verify`, `pixelflux-tegra`, `pixelflux-v4l2m2m`.
- Плата Jetson с камерами Sensing GMSL2 (владелец): `sensing-gmsl2-camera`, `can-usb`.
- ВМ с GPU NVIDIA (владелец): `nvidia`, `nvidia-container-toolkit`.
- ПК-станция с платой в режиме прошивки (владелец): `nvidia-jetpack`.

## Сломано
- `cream validate` предупреждает `validate.unit_lock` у `teleport` (3 юнита на пине cream 1.1.1) —
  предупреждение, не ошибка; разобрать после 5.0.0 (в бэклоге плана).
