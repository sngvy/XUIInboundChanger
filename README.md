# XUIInboundChanger

## Описание

Безопасное изменение ID инбаундов 3X-UI в SQLite с предварительным планом, резервной копией и транзакцией. Поддерживает обмен идентификаторов и сдвиг диапазона при конфликте.

Внешние ссылки на ID необходимо обновить вручную.

Поддерживаемые системы: Linux; root, systemd, Python 3.8+, 3X-UI.

## Установка

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/XUIInboundChanger/main/XUIInboundChanger.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s")'
```

Дополнительные параметры запуска:

- `--old ID` — текущий ID.
- `--new ID` — новый ID.
- `--mode swap|range|legacy` — обмен ID, сдвиг диапазона или исходный алгоритм.
- `--dry-run` — показать план без изменения БД и служб.
- `--service ИМЯ` — дополнительная служба, работающая с БД (можно повторять).
- `--timeout СЕК` — ожидание SQLite, 1–600 секунд (по умолчанию 60).
- `-h` / `--help` — справка.

## Настройка

- **ID инбаунда:** текущий и новый идентификаторы.
- **Режим:** при занятом новом ID выбрать обмен, сдвиг диапазона или исходный алгоритм.

## Удаление

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/XUIInboundChanger/main/XUIInboundChanger.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s") --uninstall'
```

Удаляются только локальные копии и отчёты инструмента, без изменения ID и рабочей БД.

## Файлы и службы

| Путь | Назначение |
|---|---|
| `/etc/x-ui/x-ui.db` | Рабочая база данных 3X-UI |
| `/var/backups/xui-inbound-id/` | Резервные копии и отчёты |

| Служба | Назначение |
|---|---|
| `x-ui.service` | Служба панели; временно останавливается при изменении ID |
| `subpage-server.service` | Служба страницы подписок; при наличии временно останавливается |
| `Дополнительные службы` | Остановка и запуск служб, заданных через --service |

## Диагностика

```bash
# Предварительный план обмена ID 1 и 2 без изменений
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/XUIInboundChanger/main/XUIInboundChanger.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s") --old 1 --new 2 --mode swap --dry-run'

# Состояние панели
systemctl status x-ui.service
```
