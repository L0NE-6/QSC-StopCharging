## v20 — 20261229（versionCode 2026100424）

- 扩展充电开关节点适配：补充华硕 ROG / ASUS `asuslib`（`charging_suspend_en` / `charger_limit_en` /
  `bypass_stop_charging` / `smartchg_stop_charging`）、华为 `hw_power/charger/charge_data/enable_charger`、
  `cms_class/disable_charge`，以及新机型常见的 `charge_enabled`、`charge_control_enabled`、
  `charge_charger_state`、`connect_disable`、`ChargerEnable`、`battery/device/Charging_Enable`、
  `ac/device/power_supply/usb/power_switch`；
- 通用扫描补全上述节点名的通配符匹配（仍排除 `handle_stop_charging` 与 `charge_control_limit`）；
- 靠近停充/恢复阈值时把轮询间隔从 3 秒缩短到 1 秒，减少息屏充电冲过阈值（如设 85% 停在 87%）；
- `probe.sh` 候选节点与扫描目录同步补充 `asuslib` / `hw_power` / `cms_class` 等；
- 安卓 5-17 适配版与 1-5 遗留 root 版同步更新；
- `versionCode`：2026100423 → 2026100424。

完整历史见仓库根目录 `CHANGELOG.md`。
