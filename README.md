# LX06 小爱音箱 Pro 改版固件 · 源码与热更新

LX06（1.94.14 基础）改版的优质源码与补丁热更新发布仓。

## 一键更新（OTA）
设备 Web「系统更新」页点「一键更新」，即从本仓 Releases 拉取最新补丁：
检查版本 → 下载 → MD5 校验 → 应用，失败自动回滚，不刷机、不动 /data 里的音源与设置。
- `latest.json`：最新补丁清单（version / url / md5）
- 补丁包在 Releases：`lx06_hotupdate_<版本>.tar.gz`
- 私有仓时需在 Web 系统更新页填 GitHub token；公开仓可直接拉取。

## 源码
- `source/`：当前固件（v8.3 + 热更新 8.3.1）的 canonical 源码，
  按 hotupdate baseline 清单筛选（WebUI、蓝牙、音频、FRP、热更新、AI、音乐等），
  双树一致版本。失败的旧版本、固件镜像、原厂二进制不在此列。
- `tools/`：热更新打包/超集门禁、打包脚本、EQ 生成、延迟插件与云解码 C 源码。
- `docs/`：热更新台账与严格审查报告。
- 脱敏：FRP 认证只给 `frp_preset.conf.example` 占位模板；个人账号/端口/MAC
  已占位替换；第三方音源脚本（含 API key）未收录。自用固件镜像含烘入认证，不在此发布；
  Releases 里的 `firmware-v8.3` 是公开脱敏版镜像（FRP 预置为空模板、
  内置音源已去第三方 key），可直接刷机，刷后 Web 一键更新到最新补丁。

## 发布新补丁
`./publish_ota.sh <lx06_hotupdate_X.Y.Z.tar.gz> X.Y.Z "说明"`
含密钥扫描门禁：含认证文件或密钥字符串拒绝发布。
