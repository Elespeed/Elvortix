Elvoye v1.0.2 (b6f1774) 与 Elantio 0.1.0-628586703fe3 均已升级并完成最小冒烟验收：elvoye --version/init/doctor/start、elantio version/install --check/status/comm status/comm lightning-start 全部通过；.elantio/managed 工程状态保持 healthy=true 未篡改；未修改任何 GPU 业务代码，未运行完整回归。
## 正式内核升级

Elantio 由候选内核 6285867 升级为正式内核 2e78bed580386267c3c392cba2f714006d33c99b。install.yaml、AGENTS.md 与实际安装入口一致。install --check 健康且入口已验证，version 返回已验证的 0.1.0 正式内核，comm status 返回 Elvoye 1.0.2、协议 V1 可用。GPU 工程记录已保留。仅运行上述三项冒烟，未运行完整回归。