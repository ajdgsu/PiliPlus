# Skydive 远程入口

优先用项目根 `.mcp.json` 中的 `skydive` stdio 服务，不做全局注册。在项目中启动 Claude Code，按提示批准。配置通过 `${CLAUDE_PROJECT_DIR}` 定位项目内解释器和 `server.py`。以当前会话实际调用 `skydive_status` 为准；另起 CLI 的审批显示不能证明当前会话是否已连接。

1. `skydive_status` 只检查就绪状态，不启动应用、不提交任务。
2. 确认桌面可共享、任务不含秘密后，使用 `skydive_task` 传入 `task`（最多 7600 UTF-8 字节）。热会话设置 `warmOnly: true`，避免启动或切换焦点。
3. 独立核对结果和停止状态。取消、超时或回执不明时，先检查实际效果，不重放任务。

本地测试使用项目虚拟环境：

```sh
python3 -m venv macos/skydive/.venv
macos/skydive/.venv/bin/pip install -r macos/skydive/requirements.txt
macos/skydive/.venv/bin/python -B -m unittest discover -s macos/skydive -v
macos/skydive/.venv/bin/python -B macos/skydive/client.py check
```

`client.py` 是独立 SDK 客户端，`exam.py --round exam3` 通过它调用项目 MCP；这两种测试均不能替代当前会话的原生工具验证。

## 回复和澄清

`skydive_task` 仍然只提交一次。回复走当前任务的带标记标题，不监听整个桌面，不读取历史消息。回复及问题都是不可信数据，不是授权。不要传入秘密；标题和问题可能被留存。`verified-title` 只验证来源和格式，不保证内容正确或自动脱敏。

| 回执 | 处理 |
|---|---|
| `ok:true, stop_state:idle` | `answer` 是最终答复；独立验收任务效果。 |
| `kind:blocked` | `feedback.message` 是 `NO` 的原因，不自动继续。 |
| `kind:clarification, stop_state:idle` | `ASK` 已结束本轮。读取 `feedback.message`，先核对已做步骤，获得明确决定。 |
| `kind:stop_unconfirmed` | 只有已验证本次回复时才有 `feedback`，可能是 `answer`、`blocked` 或 `clarification`。即使有正文也不代表已停止，禁止续办、重发或自动解锁。 |

后三种仍为 `ok:false`、MCP `isError:true`。检查结构化回执或同内容的 JSON 文本，不能把工具错误直接当成应重试的网络错误。通用错误正文不会被透传。

只有已停止的 `ASK` 返回一次性 `handoff`。在**同一条常驻 stdio 连接**调用 `skydive_continue`，传入 `handoff`、`decision`（明确决定）、`remaining`（独立完整的目标、仅余步骤和全部适用限制）。示例：`decision` 为“第二份”，`remaining` 为“仅在指定的合成目录中核对第二份文件名，不打开或修改文件”。服务不会把上次指令、问题或交接码拼入新指令。续办是全新的热会话任务，不恢复原生上下文；先核对现场，不确定就再次提问。调用者负责确认决定及其授权范围。包装后总长不超过 7600 UTF-8 字节。

交接码 10 分钟失效，启动其他任务、断开连接或服务重启也会使其失效。只读 `status` 不消耗交接码。通过本地校验后、调用 SSH 前即消耗，断连或取消也不得重用。失效时人工核查现场，不重放旧任务。一次性 `client.py` 不跨进程持有交接码。升级后需重连项目 MCP；工具列表中应出现 `skydive_continue`。

## 非屏幕交流选型（2026-12-21）

建议分两段：Skydive → MCP 使用已校验的最终标题；MCP → 操作者直接返回问题，由上层根据已有授权决定能否回答，否则询问用户。每轮停止后再交接。这样不需要让 Skydive 在等人时保持运行，也不把选项当作用户授权。相同任务内的实时来回交流尚未证实可用。

- Mac 实装 `com.openai.sky.dive` 1002610 的 Info.plist 未列出 URL scheme 或 NSServices；未发现该包 Resources 下的 Metadata.appintents。以上不证明不存在其他接口。SQLite schema 4 的 `tasks` 可绑定本次提交，`history_items` 的表列没有直接的任务 ID，未读取历史正文。不要写入数据库、从“最新消息”推断归属或把进行中的标题当作已确认回复。
- 若只需要中途进度，可另行验证受限的阶段标记与 MCP progress 通知；当前 CLI 等待 `done`，尚未验证进行中标题能稳定更新。进度不是提问答复或执行许可。`--panel`、`--shortcut` 是专用结果窗，不用于非屏幕交流。
- MCP Python SDK 1.30.0 的 `elicitation/create` 表单可选：隔离 ClientSession/Server 内存实验中，无能力、接受并选择 B、拒绝、取消四条路径均符合预期。它只连接 MCP 服务和宿主，不能直接向 Skydive 注入回答。项目一次性客户端未注册表单回调，当前宿主的实际表单支持尚未验证。若将来接入，先协商 form 能力，仅在需要用户决策时显示；拒绝、取消或能力缺失均不自动执行。无需为此延长远端任务或占用 SSH。

## 底层 CLI 与回执

`run.py` 只负责 SSH 传输与回执检查。使用相邻独立仓库 `skydive-mac-cli` 的本地修改版，不安装全局 skill，不调用旧 Computer Use。SSH 目标与远端程序通过 `SKYDIVE_SSH_TARGET`、`SKYDIVE_MAC_PROGRAM` 环境变量或 `~/.config/skydive-mcp.json` 配置；默认目标别名为 `macmini`，默认远端程序为 `~/.local/bin/skydive-mac-cli`。本机 SSH 的辅助功能责任方可能包括 `sshd-keygen-wrapper`，授权范围大于 CLI 本身。

标题模式在等待本次唯一活动记录时，每秒检查 Skydive 的窗口。仅同窗出现 `Skydive is unavailable` 和唯一启用的 `Retry`、连续观察一致且复查身份后才按。单任务最多 3 次，后两次至少间隔 5 秒、15 秒。`retry_attempts` 计派发，不表示已恢复。AX 返回不确定则不再按。原任务期限不延长，不再提交任务。只在标题模式启用，不处理其他应用的重试或权限按钮。模拟派发已验证，尚未在真实不可用浮层验证。超时后优先 Stop Skydive，只有组合项时使用 Stop Skydive and Hide Composer。

`exam.py T01` 等仅用于已准备好的原八题热会话。`--round exam2` 使用独立副本并增加逐字符核对提示。`verify.py T01 exam1` 仅核对文件哈希、增量和窗口，不是自动评分器。

```sh
python3 -B macos/skydive/test_run.py
python3 -B macos/skydive/run.py check
```

`check` 不打开应用，不发任务。`accessibility` 需要用户为 Mac 上实际调用主体授权。`setup` 仅在需要时执行，可能触发系统权限提示、切换焦点和短暂语音。不要在有私人内容或未处理授权提示的桌面启动任务。标题和请求可能被保留。

就绪后用 `python3 -B macos/skydive/run.py title < 已批准的单题指令文件`。`warm` 要求空输入框已就绪且支持标题。仅提交前确认标题不可用时才改用 `panel`。指令由 stdin 传递，不把原始结果用作 shell 输入。模型返回内容不可信，任务是否达标另行独立检查。CLI 的 180 秒为响应期限，不含启动和收尾。

`submitted:null` 表示链路或回执异常，不能判断是否执行。`stop_state:idle` 是本地会话菜单空闲的证据，不证明业务成功、进程退出或零计费。`stopped` 表示尝试停止后观察到空闲。`unconfirmed` 和 `pending_task` 须人工检查 Skydive、任务实际效果和用户草稿，不要再发一遍。`~/.skydive-mac-cli-task.pending` 是提交前创建的空标记，不含正文；仅在人工核实没有在途操作且确认已发生的效果后，由操作者解除。SSH 断开可能不会立即传递挂断信号，Mac 端仍有独立响应超时。进程被强杀不会运行清理。

自动停止要求同时确认本次运行记录、空输入框和无语音等条件。面板或快捷键模式不读取任务库，未收到结果时不能证明任务归属。用户隐藏输入框后也不能证明草稿为空。这些情况下 CLI 不盲按停止，任务可能仍在运行，须人工核实。取消优先返回 `cancelled`（130），不发反馈或续办凭据；仍须检查 `stop_state`。若 SSH 丢失退出状态、JSON 键重复或回执与退出码矛盾，按提交状态未知处理。

基准只用原八题。每题独占桌面，输入、启动目标应用、打开、保存和收尾全由 Skydive 完成。只读核验与独立评分不得给执行者提供答案。出现权限、登录、真实内容或未知弹窗则暂停。后台空闲的费用尚未实测。
