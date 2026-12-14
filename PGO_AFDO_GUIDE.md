# HiPerf → AutoFDO 迁移与使用指南

## 1. 迁移包内容

Ubuntu WSL 内的目录：

```text
/home/seasun/pgo/
├── README.md
├── scripts/
│   ├── pgo_hiperf.ps1
│   ├── make_afdo_text.py
│   ├── run_text2afdo.sh
│   ├── afdo_coverage.py
│   └── merge_afdo.ps1
└── autofdo/
    └── build/                 # 仅运行所需文件，不含源码和构建缓存
        ├── create_llvm_prof
        ├── libllvm_propeller_*.so
        └── third_party/       # 必需的 glog/LLVM 动态库
```

这是**可运行的 AutoFDO 最小运行时**，不包含完整 AutoFDO 源码。需要重新开发或编译 AutoFDO 时，请另外迁移源码并新建干净的构建目录。

WSL 导出包：

```text
D:\backup\pgo-ubuntu-20261207.tar
```

## 2. 新机器需要额外安装的 Windows 依赖

WSL 导出包不包含 Windows 侧程序，因此仍需准备：

1. HDC 和设备驱动，确保 `hdc` 在 PATH 中；
2. Python 3；
3. Windows LLVM 工具：
   - `llvm-readelf.exe`；
   - `llvm-profdata.exe`；
   - 可选 `llvm-nm.exe`、`llvm-addr2line.exe`；
4. 游戏符号文件和需要离线处理的采样数据。

`hiperf` 运行在设备上，不需要安装到 PC。

## 3. 导入 WSL

如果新机器已有名为 `Ubuntu` 的发行版，建议导入为独立名称 `Ubuntu-PGO`，避免覆盖现有环境。

```powershell
wsl --install --no-distribution
```

已经启用 WSL 时可跳过上面的安装步骤。然后：

```powershell
New-Item -ItemType Directory -Force "D:\wsl\Ubuntu-PGO"
wsl --import Ubuntu-PGO "D:\wsl\Ubuntu-PGO" "D:\backup\pgo-ubuntu-20261207.tar"
wsl -d Ubuntu-PGO -- bash -c "whoami; ls -l /home/seasun/pgo"
```

如果希望默认仍以 `seasun` 登录，而导入后变成了 root，可执行：

```powershell
wsl -d Ubuntu-PGO --user root -- bash -c "printf '[user]\ndefault=seasun\n' > /etc/wsl.conf"
wsl --shutdown
```

随后重新启动：

```powershell
wsl -d Ubuntu-PGO
```

## 4. 验证 AutoFDO 运行时

```powershell
wsl -d Ubuntu-PGO -- bash -c '
export LD_LIBRARY_PATH=/home/seasun/pgo/autofdo/build:/home/seasun/pgo/autofdo/build/third_party/glog:/home/seasun/pgo/autofdo/build/third_party/llvm-project/llvm/lib
ldd /home/seasun/pgo/autofdo/build/create_llvm_prof | grep "not found" && exit 1
/home/seasun/pgo/autofdo/build/create_llvm_prof --version
'
```

`run_text2afdo.sh` 已自动设置这些动态库路径，正常转换时不需要手工设置 `LD_LIBRARY_PATH`。

## 5. 将脚本复制到 Windows 固定目录

不要直接从 `\\wsl.localhost` 路径运行主脚本；当前路径转换器只处理 Windows 盘符路径。

```powershell
wsl -d Ubuntu-PGO -- bash -c '
mkdir -p /mnt/d/PGO
cp -a /home/seasun/pgo/scripts/. /mnt/d/PGO/
cp /home/seasun/pgo/README.md /mnt/d/PGO/README.md
'
```

之后使用：

```text
D:\PGO\pgo_hiperf.ps1
D:\PGO\make_afdo_text.py
D:\PGO\run_text2afdo.sh
D:\PGO\afdo_coverage.py
```

`pgo_hiperf.ps1`、`make_afdo_text.py`、`run_text2afdo.sh` 必须保持在同一目录；建议将覆盖分析和批量合并脚本也一起复制。

## 6. 准备符号文件

libunity/libil2cpp 分别需要与设备上运行的 so **同一次构建**的符号文件，并且包含：

- 函数符号；
- `.debug_info`；
- `.debug_line`；
- 最好有 build-id。

检查：

```powershell
$llvm = "D:\HarmonySDK\sdk\default\10\native\llvm\bin"
& "$llvm\llvm-readelf.exe" -S "<符号文件>" | Select-String '\.debug_info|\.debug_line'
& "$llvm\llvm-readelf.exe" -n "<符号文件>" | Select-String 'Build ID'
```

只有 `.symtab` 不足以生成行级 afdo。当前已有的 il2cpp 符号文件仍属于这种情况；要生成 il2cpp afdo，需准备同构建、带 DWARF 的文件。

非 root 设备要求游戏包 debuggable/profileable。调整调试属性时，保持 native Release so 不变。

## 7. 一键采集并生成 afdo

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "D:\PGO\pgo_hiperf.ps1" `
  -Package "com.xxx.yyy.zzz" `
  -Duration 60 `
  -SampleFrequency 1000 `
  -SymbolsSo "<同构建且带DWARF的libunity.dbg.so>" `
  -Il2CppSymbolsSo "<同构建且带DWARF的libil2cpp.so>" `
  -WorkDir "D:\projects\pgo\run1" `
  -OutPrefix "D:\projects\pgo\run1\swordm3d" `
  -WslDistribution "Ubuntu-PGO" `
  -AutofdoDir "/home/seasun/pgo/autofdo/build"
```

如果 Python/LLVM 路径不同，追加：

```powershell
-PythonPath "C:\...\python.exe" `
-LlvmReadelf "D:\...\llvm-readelf.exe"
```

脚本阶段：

```text
Record → Dump → Extract → Pull → ConvertText → UnityAfdo → Il2CppAfdo
```

设备端不需要 `--symbol-dir` 或 dump 的 `--sympath`；最终符号化由 `create_llvm_prof --binary` 完成。

## 7A. 主动控制采样时长（任意时长）

固定时长一键采集使用 `-Duration 60`。如果用例时长不固定，可改为跨多次命令控制同一个用例：

### Prepare：创建新用例并准备采集

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "D:\PGO\pgo_hiperf.ps1" `
  -Package "com.xxx.yyy.zzz" `
  -SampleFrequency 1000 `
  -WorkDir "D:\projects\pgo\control1" `
  -Action Prepare
```

此时只是准备事件和输出文件，尚未开始采样，不需要设置 Duration。

默认采样频率为 **1000 Hz**，并且**不采集 dwarf 调用栈**，以减小 perf.data 和 Dump/Extract 开销。当前 AutoFDO 文本转换只使用顶层 IP 与 mmap2，因此默认模式足够生成 afdo。

如果需要保留 dwarf 调用栈用于其他性能分析，在 Prepare 或固定时长 Record 时显式添加：

```powershell
-EnableCallStack
```

该选项会保存到 `pgo_run_state.json`，后续 Start/Pause/ResumeSampling/Stop 使用同一配置。开启后可使用 `-SampleFrequency 1000` 或按需降低频率，进一步控制文件大小。

### Start：进入目标测量区间时开始

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "D:\PGO\pgo_hiperf.ps1" `
  -WorkDir "D:\projects\pgo\control1" `
  -Action Start
```

### 可选：暂停和恢复

```powershell
# 暂停
-Action Pause

# 恢复采样；注意这不是流程续跑参数 -Resume
-Action ResumeSampling
```

### Stop：用例结束时主动停止并落盘

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "D:\PGO\pgo_hiperf.ps1" `
  -WorkDir "D:\projects\pgo\control1" `
  -Action Stop
```

Stop 会检查 perf.data 非空并验证 PERFILE2 头，随后把 Record 标记为完成。

### 继续后续处理，不重新采集

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "D:\PGO\pgo_hiperf.ps1" `
  -WorkDir "D:\projects\pgo\control1" `
  -WslDistribution "Ubuntu-PGO" `
  -AutofdoDir "/home/seasun/pgo/autofdo/build" `
  -Resume
```

状态保存在 `WorkDir/pgo_run_state.json`，包含 Prepared/Recording/Paused/Stopped 等采样状态。多个用例使用不同 WorkDir 和设备输出目录；同一设备同一时间只运行一个 controlled hiperf record 实例。

## 8. 输出文件

```text
D:\projects\pgo\run1\ips.txt
D:\projects\pgo\run1\execseg.txt
D:\projects\pgo\run1\pgo_run_state.json
D:\projects\pgo\run1\swordm3d.libunity.txt
D:\projects\pgo\run1\swordm3d.libil2cpp.txt
D:\projects\pgo\run1\swordm3d.libunity.afdo
D:\projects\pgo\run1\swordm3d.libil2cpp.afdo
```

设备原始数据保留于：

```text
/data/local/tmp/pgo/run_<时间戳>/
```

## 9. 失败后断点续跑

自动从首个未完成阶段继续：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "D:\PGO\pgo_hiperf.ps1" `
  -WorkDir "D:\projects\pgo\run1" `
  -WslDistribution "Ubuntu-PGO" `
  -AutofdoDir "/home/seasun/pgo/autofdo/build" `
  -Resume
```

不需要重新采集。已完成的本地输出如果被删除，脚本会自动补跑对应阶段。

查看状态：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "D:\PGO\pgo_hiperf.ps1" `
  -WorkDir "D:\projects\pgo\run1" `
  -Status
```

强制从某阶段及其后续阶段重跑：

```powershell
-FromStage ConvertText
```

可选阶段：

```text
Record, Dump, Extract, Pull, ConvertText, UnityAfdo, Il2CppAfdo
```

补充或更换 il2cpp 符号时，使用 `-Resume`；脚本会自动重新生成 il2cpp 文本，不重建仍有效的 libunity.afdo。

## 10. 手动处理已有数据

生成 AutoFDO 文本：

```powershell
python "D:\PGO\make_afdo_text.py" `
  "<ips.txt>" "<execseg.txt>" "<输出前缀>" `
  --pid <游戏PID> `
  --libunity-symbols "<libunity.dbg.so>" `
  --libil2cpp-symbols "<带DWARF的libil2cpp.so>"
```

注意：IP 文件和 mmap2 必须属于同一游戏进程。系统级 `-a` 采集需要先按 PID 过滤 IP。

单独转换 libunity：

```powershell
wsl -d Ubuntu-PGO -e bash `
  /mnt/d/PGO/run_text2afdo.sh `
  /mnt/d/<路径>/libunity.dbg.so `
  /mnt/d/<路径>/swordm3d.libunity.txt `
  /mnt/d/<路径>/swordm3d.libunity.afdo `
  /home/seasun/pgo/autofdo/build/create_llvm_prof
```

内部关键参数：

```text
--profiler=text --use_lbr=false --format=extbinary
```

当前没有 LBR range/branch 数据，必须保留 `--use_lbr=false`。

## 11. 检查 afdo 覆盖

```powershell
python "D:\PGO\afdo_coverage.py" "<profile.afdo>"
```

默认关注真实跑图业务热点，不再关注早期启动阶段的 FormatIntAsDecimal 和 ComputeShader 配置加载。

自定义关键词：

```powershell
python "D:\PGO\afdo_coverage.py" "<profile.afdo>" `
  "TextureStreaming" "LZ4" "BatchRendererGroup"
```

`afdo_coverage.py` 中 Windows `llvm-profdata.exe` 的路径如果与默认 SDK 路径不同，需要修改脚本的 `BIN` 常量。

## 12. 多用例自动化与多场景合并

### 12.1 每个用例独立保存状态

自动化跑多个用例时，每个用例使用独立 WorkDir：

```text
D:\projects\pgo\cases\case1
D:\projects\pgo\cases\case2
D:\projects\pgo\cases\case3
```

每个用例按自己的业务标记执行：

```text
Prepare → Start → 任意时长 → Stop → Resume
```

Prepare 会创建带毫秒和进程号的设备目录，避免连续用例覆盖。默认 1000 Hz 且不采 dwarf；需要调用栈时在该用例 Prepare 或固定时长 Record 时添加 `-EnableCallStack`。

失败用例可以修复后单独 `-Resume`，不需要重新采集其他用例。只有对应 `UnityAfdo` 或 `Il2CppAfdo` 已完成且文件有效的用例才会进入最终合并。

### 12.2 批量合并所有有效用例

新增脚本：

```text
D:\PGO\merge_afdo.ps1
```

执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "D:\PGO\merge_afdo.ps1" `
  -InputRoot "D:\projects\pgo\cases" `
  -OutputDir "D:\projects\pgo\merged"
```

脚本会递归查找各用例的 `pgo_run_state.json`，并：

- 分别处理 libunity/libil2cpp，不跨 DSO；
- 跳过未完成、缺失或损坏的 profile；
- 用 SHA-256 按内容去重，避免同一产物被重复加权；
- 用 `llvm-profdata merge --sample` 合并；
- 校验合并后的 head 样本数等于所有输入之和；
- 输出每个输入和最终文件的哈希、函数数、样本数。

输出：

```text
D:\projects\pgo\merged\merged.libunity.afdo
D:\projects\pgo\merged\merged.libil2cpp.afdo
D:\projects\pgo\merged\merge_manifest.json
D:\projects\pgo\merged\merge_report.txt
```

如果某个 DSO 没有有效输入，只跳过该 DSO，不影响另一个 DSO。已有输出默认不会被覆盖；确认需要替换时使用新 OutputDir，或显式添加：

```powershell
-Force
```

LLVM 路径不同时追加：

```powershell
-LlvmProfdata "D:\...\llvm-profdata.exe"
```

### 12.3 手工合并少量 profile

```powershell
$profdata = "D:\HarmonySDK\sdk\default\10\native\llvm\bin\llvm-profdata.exe"
& $profdata merge --sample run1.libunity.afdo run2.libunity.afdo -o merged.libunity.afdo
& $profdata merge --sample run1.libil2cpp.afdo run2.libil2cpp.afdo -o merged.libil2cpp.afdo
```

不要跨 DSO 合并。采样时间越长，样本越多，在合并结果中权重也越高。

## 13. 接入编译

分别应用到各模块的编译阶段：

```text
libunity:  -fprofile-sample-use=<路径>/libunity.afdo
libil2cpp: -fprofile-sample-use=<路径>/libil2cpp.afdo
```

不要将同一个 afdo 同时用于两个模块。`-fprofile-sample-use` 与插桩式 `-fprofile-use` 互斥，不能同时使用。

## 14. 关键注意事项

1. 当前 hiperf dwarf perf.data 与 Linux perf/quipper 不兼容，使用 dump → 文本转换路线。
2. 符号必须与设备 so 同构建，且带 DWARF 行号。
3. 一次 perf 可生成两个 afdo，但必须分别分类、换算和转换。
4. hiperf 失败也可能返回退出码 0，主脚本会检查输出文件是否存在且非空。
5. 采样代表性比单纯拉长时长更重要；拉长采样会近似线性增大文件，但优化收益通常边际递减。
6. 最终验证真实业务场景、P95/P99 帧时间、功耗和温度，并在关闭重型 trace 后做轻量 A/B。
