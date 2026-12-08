# AutoDL 抢卡监视器

AutoDL（autodl.com）的实例**关机后不会排队、必须机器上真的有空闲卡才能开机**。这个工具就是替你盯着的：

- 每 15 秒查一次库存，**实例所在机器一有空闲 GPU 就弹窗**（Windows 桌面通知 + 提示音），还可以自动帮你开机；
- 查不到卡时安静等待，控制台只打心跳；
- token 快过期/失效时会弹红色告警提醒你换。

纯 Windows 原生实现（PowerShell 5.1 + Python 3 + WPF 弹窗），**不需要开浏览器**、不需要油猴脚本。

---

## 两种模式

| 模式 | 脚本 | 用途 |
| --- | --- | --- |
| **抢卡（默认）** | `start-stock.cmd` → `watch-stock.ps1` | 实例关着，等机器空出 GPU 就通知/自动开机 |
| SSH 监控 | `start-watch.cmd` → `watch.ps1` | 实例开着，SSH 上去跑 `nvidia-smi`，看有没有空卡可跑任务 |

抢卡走 AutoDL 网页接口（和设备列表同源），SSH 模式靠 `paramiko` 连实例（`pip install paramiko`）。

---

## 快速开始（抢卡模式）

1. **准备配置**

   ```powershell
   Copy-Item config.example.json config.json
   ```

2. **填 token**（有效期约 1 个月，过期重填）
   - 浏览器登录 https://www.autodl.com
   - F12 → Application → Local Storage → `https://www.autodl.com`
   - 复制 **`token`**（以 `eyJ` 开头）→ `stock.token`
   - 复制 **`app_version`** 里的 `version`（如 `v6.61.1`）→ `stock.appVersion`

3. **填实例 uuid**
   - 控制台实例列表里能看到；也可以先跑一次 `python autodl.py check` 看返回。

4. **双击 `start-stock.cmd`**，窗口保持开着就行。

5. 先看看弹窗长什么样（可选）：

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\watch-stock.ps1 -Test
   ```

---

## 检测逻辑

```
每 15 秒：
  GET /api/v1/instance            # 你的实例状态
  GET /api/v1/user/machine/list   # 全国机器库存
  → 实例所在 machine 的 gpu_idle_num >= 实例需要的卡数？
      是 → 弹窗「GPU 空出来了！」+ power_on（可关）
      否 → 继续等（控制台打一行心跳）
```

控制台输出示例（心跳）：

```
2026-12-08 19:33:12 [OK] 启动抢卡监视：实例 1a2b3c4d-5e6f7890，每 15 秒查一次，自动开机=True
[19:33:13] 第 1 次检查：307机 vGPU-48GB 空闲 0/10 · 继续等
[19:33:28] 第 2 次检查：307机 vGPU-48GB 空闲 0/10 · 继续等
```

窗口标题实时显示上次检查结果，切到别的窗口也能瞄一眼。

---

## 配置（`config.json`）

```jsonc
{
  "stock": {
    "token": "...",                 // 必填，见上
    "appVersion": "v6.61.1",        // 必填，见上
    "instanceUuid": "...",          // 要开机的那台实例
    "autoPowerOn": true,            // false = 只弹窗，你自己去点
    "intervalSeconds": 15,          // 查询间隔
    "scanOtherMachines": true,      // 顺便列出别处同型号空闲卡
    "gpuNameKeyword": ""            // 限定显卡名，留空=不限制
  },
  "alert": {
    "repeatMinutes": 5,             // 有卡后每 N 分钟重复提醒
    "popupAutoCloseSeconds": 120,   // 弹窗自动关闭
    "soundEnabled": true,           // 提示音
    "muteMinutes": 120              // 弹窗里点"静音"后静音多久
  }
}
```

---

## 行为细节

- **自动开机**：`autoPowerOn=true` 时，检测到可开机就调 `POST /api/v1/instance/power_on`，弹窗里会显示"已发送开机指令"；失败会写日志。
- **重复提醒**：弹一次后每 `repeatMinutes` 再弹，直到实例开机（或你关掉脚本）。
- **防刷屏**：日志文件只记状态变化和每 5 分钟一条；控制台每轮打心跳。
- **token 失效**：`get_user_info` 要求 token 有效，失效时弹红色窗口（`no_token` / `AuthorizeFailed` / 401 / 403）。
- **静音**：弹窗右上角"静音 N 分钟"会把状态写进 `state\`，重启也记得。

---

## 开机自启

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-autostart.ps1
# 取消
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Remove
```

默认用「启动」文件夹快捷方式（免管理员）；`-Mode Task` 可注册计划任务（需管理员，带失败重试）。`-Script watch.ps1` 可改成自启 SSH 监控。

---

## 文件说明

| 文件 | 作用 |
| --- | --- |
| `start-stock.cmd` / `watch-stock.ps1` | 抢卡主程序 |
| `autodl.py` | AutoDL 接口封装（`check` / `poweron`，输出单行 JSON） |
| `show-alert.ps1` | WPF 弹窗 + 提示音 + 静音/自动关闭 |
| `config.example.json` | 配置模板（复制成 `config.json`） |
| `start-watch.cmd` / `watch.ps1` / `probe.py` | SSH 版：监控 GPU 使用率 |
| `install-autostart.ps1` / `run-watch-hidden.vbs` | 开机自启、无窗口后台启动 |
| `logs\` / `state\` | 日志、上次提醒时间（自动生成） |

---

## 已知限制 / 坑

- **数据盘绑定机器**：你的实例固定在某台机器上，那台没卡就只能等；别的机器有卡 ≠ 你能用（要新建实例重装环境）。脚本会把别处空闲卡列出来，仅供参考。
- **PowerShell 5.1 编码**：所有 `.ps1` 必须是 **UTF-8 with BOM**，否则中文会乱码、语法报错。改脚本后记得补 BOM。
- **实例关机时 SSH 连不上**：SSH 模式会报 `connect_failed`，正常现象。
- **token 会过期**（约 1 个月），过期后所有请求 401。
- **这是非官方接口**：AutoDL 改版时字段可能变，`autodl.py` 里的解析要跟着调。

---

## 安全提醒

- `config.json` 里有 token 和 root 密码，**不要提交**（已在 `.gitignore` 里）。
- token 等价于账号登录态，泄露等于账号被别人用。