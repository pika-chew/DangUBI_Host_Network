<p align="center">
  <img src="docs/images/ansible-logo.png" alt="Ansible" width="160">
</p>

# DangUBI Host Network

OpenStack(kolla-ansible) 멀티노드 배포 전에 필요한 **호스트 네트워크 상태를 Ansible로 점검**하는 저장소입니다.
노트북 3대(컨트롤러)와 PC 1대(컴퓨트)로 구성된 클러스터를 대상으로 합니다.

## 1. 멀티노드 네트워크 구조

### 노드 구성

| 호스트 | 그룹 | 장비 | 관리망 IP (`mgmt_ip`) | 외부망 IP (`ext_ip`) | 망이 붙는 인터페이스 (`mgmt_if`) |
|---|---|---|---|---|---|
| os-ctl1 | controllers | 노트북 | 10.10.0.11 | 10.20.0.2 | `br-mgmt` (브리지) |
| os-ctl2 | controllers | 노트북 | 10.10.0.12 | 10.20.0.3 | `br-mgmt` (브리지) |
| os-ctl3 | controllers | 노트북 | 10.10.0.13 | 10.20.0.4 | `br-mgmt` (브리지) |
| os-cmp1 | computes | PC | 10.10.0.14 | 10.20.0.5 | `br-mgmt` (브리지) |

SSH 접속 주소(`ansible_host`)와 계정(`ansible_user`)은 커밋하지 않고 각자 로컬의 `ansible/inventory/hosts.yml`에 둡니다. 저장소에는 템플릿 [`hosts.example.yml`](ansible/inventory/hosts.example.yml)만 있습니다.

### 네트워크

| 네트워크 | 대역 | 용도 |
|---|---|---|
| 업링크 | `wlo1` (Wi-Fi) | 인터넷으로 나가는 기본 경로 |
| 관리망 | `10.10.0.0/24` | kolla 관리망. 노드 간 API·DB·메시지 큐 통신 |
| 외부망 | `10.20.0.0/24` | Neutron 외부망. VM의 floating IP 대역 |
| 내부 VIP | `10.10.0.10` | 관리망 VIP (keepalived). 컨트롤러 중 한 대가 보유 |
| NAT VIP | `10.20.0.1` | 외부망의 게이트웨이 (keepalived). 컨트롤러 중 한 대가 보유 |
| Ansible 제어 | Tailscale (`100.x.x.x`) | 작업자 PC에서 각 노드로 SSH 접속. 컨트롤러 3대가 관리망·외부망 대역을 서브넷 라우터로 광고 |

![OpenStack 클러스터 네트워크 구성도](docs/images/network-topology.jpg)

### 핵심 포인트

- **모든 노드는 1Gbps 허브·L2 스위치 하나로 연결됩니다.** 관리망과 외부망이 같은 L2 세그먼트를 공유합니다.
- **관리망과 외부망은 같은 인터페이스를 씁니다.** 모든 노드에서 유선 NIC(컨트롤러 `enp2s0`, 컴퓨트 `enp3s0`)를 포트로 둔 `br-mgmt` 브리지에 두 대역의 IP가 함께 붙습니다.
- **컨트롤러의 veth pair.** `veth-host`는 `br-mgmt`에 포트로 꽂히고, 반대쪽 `veth-neutron`은 Neutron이 외부 인터페이스로 가져갑니다. 이 pair는 `veth-neutron.service`(systemd)가 부팅할 때 만들고(br-mgmt가 생길 때까지 최대 30초 대기), NetworkManager는 두 인터페이스를 관리하지 않도록(`unmanaged`) 설정합니다.
- **NetworkManager 관리 제외.** OVS·Neutron·Nova가 만드는 장치(`br-ex`, `br-int`, `br-tun`, `ovs-system`, `qvo*`, `qvb*`, `qbr*`, `tap*`, `vxlan*`)와 컨트롤러의 veth pair는 `/etc/NetworkManager/conf.d/99-openstack.conf`로 관리 대상에서 뺍니다. 관리 대상이면 NetworkManager가 자동 프로필·DHCP를 시도하거나 링크를 내렸다 올려서 외부망 경로가 끊길 수 있습니다.
- **컴퓨트의 dummy 포트.** 컴퓨트의 `br-mgmt`에는 `enp3s0`과 함께 항상 켜져 있는 `dummy-mgmt`가 꽂혀 있습니다. 랜선이 빠져도 IP가 브리지에 남아서, 컴퓨트가 자기 IP로 붙는 Cinder iSCSI 볼륨(target `10.10.0.14:3260`)이 끊기지 않습니다.
- **외부망은 NAT으로 인터넷에 나갑니다.** 컨트롤러는 IP 포워딩을 켜고, `10.20.0.0/24`에서 나가는 트래픽을 `wlo1`로 MASQUERADE합니다. VIP가 어느 컨트롤러로 넘어가도 NAT이 되도록 3대 모두 같은 규칙을 둡니다. 규칙은 `/etc/iptables/rules.v4`(MASQUERADE 한 줄과 ACCEPT 기본 정책만)에 두고, 부팅 때 `netfilter-persistent`가 복원합니다. Tailscale 규칙은 이 파일에 넣지 않고 tailscaled가 시작하며 직접 만듭니다.
- **NAT VIP `10.20.0.1`**은 외부망의 기본 게이트웨이입니다. 호스트에 설치한 keepalived(VRID 52, Kolla 내부 VIP의 keepalived 컨테이너와 별개)가 컨트롤러 3대 중 한 대에 VIP를 올리고, VIP를 가진 노드에서만 NAT 경로가 실제로 쓰입니다. 그 노드의 Wi-Fi 업링크로 인터넷에 못 나가거나, IP 포워딩이나 MASQUERADE 규칙이 없으면 다른 컨트롤러가 VIP를 가져갑니다.
- **컴퓨트 노드에는 qrouter와 br-ex가 없습니다.** VM 트래픽은 VXLAN 터널(관리망)을 타고 컨트롤러의 qrouter로 가서 외부로 나갑니다.

## 2. 폴더 구조

```
.
├── README.md
├── .gitignore                      # hosts.yml, vars/vault.yml, vault 비밀번호 파일 제외
├── .claude/skills/
│   ├── readme-sync/                # Claude Code 스킬: 푸시 전에 변경 사항을 README에 반영
│   └── git-workflow/               # Claude Code 스킬: develop 파생 브랜치 → 작은 커밋 → PR → Codex 리뷰 검토
├── docs/images/                    # README 이미지
└── ansible/
    ├── ansible.cfg                 # 인벤토리·roles 경로, sudo, SSH 설정
    ├── inventory/
    │   ├── hosts.example.yml       # 인벤토리 템플릿 (controllers / computes 그룹, 호스트별 IP)
    │   ├── hosts.yml               # 실제 인벤토리. 템플릿을 복사해 만듦 (커밋 제외)
    │   └── group_vars/
    │       ├── all.yml             # 공통: uplink_if, ext_cidr, nat_vip, net_prefix, mgmt_cidr, NM 관리 제외 공통 목록
    │       ├── controllers.yml     # mgmt_if: br-mgmt (포트 enp2s0), 덮개 절전 무시·IP 포워딩 켬, NM 관리 제외에 veth 추가
    │       └── computes.yml        # mgmt_if: br-mgmt (포트 enp3s0, dummy-mgmt), 덮개·포워딩 관리 안 함
    ├── vars/
    │   ├── vault.example.yml       # Vault 비밀값 템플릿 (Slack Webhook, healthchecks.io Ping key·API key, keepalived 인증 비밀번호)
    │   └── vault.yml               # 실제 비밀값. 템플릿을 복사해 ansible-vault로 암호화 (커밋 제외)
    ├── playbooks/
    │   ├── base.yml                # 호스트 기본 설정 적용 (base role)
    │   ├── uplink.yml              # 업링크 Wi-Fi 안정화·감시 (wifi, net_watchdog, healthchecks role)
    │   ├── mgmt_bridge.yml         # 컴퓨트의 관리망·외부망 IP를 물리 NIC에서 br-mgmt로 옮김
    │   ├── nat.yml                 # 컨트롤러 외부망 MASQUERADE와 부팅 시 복원 (nat role, 한 대씩)
    │   ├── keepalived.yml          # 컨트롤러 NAT VIP를 keepalived로 관리 (한 대씩, inventory 순서)
    │   ├── nm_unmanaged.yml        # NetworkManager 관리 제외 장치 (99-openstack.conf, 모든 노드, 한 대씩)
    │   ├── veth_neutron.yml        # 컨트롤러 veth-neutron.service (한 대씩), -e veth_neutron_reattach=true 면 다시 붙이기만
    │   ├── cinder_loop_dio.yml     # cinder_data.img loop direct I/O (대상 목록만 켬, 지금은 비어 있어 모두 DIO=0, 한 대씩)
    │   └── verify.yml              # 네트워크·기본 설정·업링크 감시 상태 점검 (읽기 전용)
    └── roles/
        ├── base/                   # 호스트 기본 설정 (현재 수동 구성 상태를 코드로 표현)
        │   ├── README.md           # 항목별 설명, 변수, 하지 않는 것과 이유
        │   ├── defaults/main.yml   # 기본 변수 (절전 target, chrony 파일 내용·켜기 여부 등)
        │   ├── handlers/main.yml   # chrony reload/restart (logind 재시작 handler 없음)
        │   └── tasks/
        │       ├── main.yml        # 아래 파일을 순서대로 import
        │       ├── hostname.yml    # 호스트명 = inventory_hostname 확인 (다르면 실패)
        │       ├── hosts_file.yml  # /etc/hosts: 127.0.1.1 제거, 누락된 mgmt_ip 매핑만 추가
        │       ├── power.yml       # 절전 target mask, 컨트롤러 덮개 절전 무시 drop-in
        │       ├── firewall.yml    # ufw 비활성 (미설치 노드는 건너뜀)
        │       ├── sysctl.yml      # 컨트롤러: net.ipv4.ip_forward=1 (99-forward.conf)
        │       └── chrony.yml      # chrony 설치·실행, NTP 소스 파일
        ├── wifi/                   # Wi-Fi 절전 끔, 자동 연결 무한 재시도 (연결을 끊지 않고 값만 바꿈), 전역 기본값 drop-in
        ├── net_watchdog/           # 1분마다 업링크 ping → 끊기면(need-auth 포함) Wi-Fi만 재연결, Slack으로 복구 알림
        ├── healthchecks/           # 노드별 1분 healthchecks.io 핑, API로 check Period·Grace 설정
        ├── mgmt_bridge/            # 컴퓨트 br-mgmt 프로필 생성, IP를 끊김 없이 옮기고 실패하면 되돌리는 전환 스크립트
        ├── nat/                    # MASQUERADE 규칙, netfilter-persistent enable, rules.v4 관리 파일 (reload·iptables-save 안 함)
        ├── veth_neutron/           # veth-neutron.service 유닛(기존 파일 그대로), enable·start, reattach.yml(restart 후 master·UP 확인)
        ├── nm_unmanaged/           # 99-openstack.conf (그룹별 목록, 보호 장치가 걸리면 실패), 바뀌면 nmcli general reload conf
        ├── cinder_loop_dio/        # 대상 노드: drop-in(ExecStartPost)으로 부팅 때 loop DIO=1 / 그 밖: DIO=0, drop-in 삭제 / 점검
        ├── keepalived/             # NAT VIP VRRP 설정·게이트웨이 점검(포워딩·MASQUERADE·업링크)·Slack 인수 알림, 프로필의 고정 VIP 제거
        ├── verify_base/tasks/      # base 설정 점검: 호스트명·이름 해석, 절전, ufw, 포워딩 파일, chrony 동기화
        ├── verify_uplink/tasks/    # uplink 점검: Wi-Fi 절전·재시도 값, NM 기본 절전 값, watchdog·핑 타이머와 마지막 실행 결과
        └── verify_network/tasks/
            ├── main.yml            # 점검 순서. 노드 종류별 항목은 group_names로 선택
            ├── route.yml           # 전체: 기본 경로가 uplink_if인지
            ├── mgmt_addr.yml       # 전체: mgmt_if에 관리망·외부망 IP가 있는지
            ├── tailscale.yml       # 전체: tailscaled, accept-routes·accept-dns·ssh·shields-up 끔, 광고 대역(컨트롤러만 관리망·외부망), 테이블 52에 클러스터 대역 없음
            ├── nm_unmanaged.yml    # 전체: 실제 적용된 unmanaged-devices 값, 목록 장치 unmanaged·보호 장치 관리 중
            ├── compute_bridge.yml  # 컴퓨트: br-mgmt 포트(enp3s0, dummy-mgmt), 부팅 시 자동 연결 프로필
            ├── controller_bridge.yml # 컨트롤러: br-mgmt 프로필 값(IP·never-default·STP), br-mgmt-uplink(enp2s0 → br-mgmt), 다른 유선 자동 연결 없음
            ├── veth.yml            # 컨트롤러: veth pair(master br-mgmt, 양쪽 UP), 서비스 active·enabled, NetworkManager, veth-neutron이 OVS br-ex 포트인지
            ├── nat.yml             # 컨트롤러: NAT VIP, IP 포워딩, MASQUERADE(실행·저장), FORWARD 정책, 부팅 복원 서비스, Tailscale 훅·저장 규칙
            └── keepalived.yml      # 컨트롤러: keepalived 실행·VRRP 상태, 고정 VIP 없음, VIP 보유 노드가 정확히 한 대 (컨트롤러 전체를 점검할 때만)
```

점검 태스크는 `조회(get) → 판정(assert)` 쌍으로 되어 있고, 이름도 `<대상> | get …`, `<대상> | assert …` 형식으로 맞췄습니다.

## 3. Ansible 명령어

모든 명령은 **`ansible/` 디렉터리에서** 실행합니다. `ansible.cfg`가 이 디렉터리에 있어서, 다른 곳에서 실행하면 인벤토리와 role을 찾지 못합니다.

```bash
cd ansible
```

### 실행 전 준비

1. 인벤토리 템플릿을 복사하고 `<tailscale-ip>`, `<ssh-user>`를 실제 값으로 채웁니다.
   ```bash
   cp inventory/hosts.example.yml inventory/hosts.yml
   ```
2. 작업자 PC와 모든 노드가 Tailscale에 연결되어 있어야 합니다.
3. 각 노드 계정에 SSH 키로 로그인할 수 있어야 합니다. (`ssh-copy-id <user>@<ansible_host>`)
4. `host_key_checking = True`이므로 각 노드에 한 번 `ssh`로 접속해 known_hosts에 등록합니다.
5. 실행하면 처음에 `BECOME password:`(sudo 비밀번호)를 한 번 묻습니다. 이 값을 모든 노드에 똑같이 사용합니다.

### 인벤토리 확인

```bash
ansible-inventory --graph                 # 그룹과 호스트 트리
ansible-inventory --graph --vars          # 호스트별 변수까지
ansible-inventory --host os-ctl1          # 특정 호스트에 적용되는 변수
ansible all -m ping                       # 모든 노드 SSH·Python 연결 확인
```

### 호스트 기본 설정 (base)

이미 손으로 구성된 노드의 상태를 코드로 옮긴 것이라, **check 결과가 `changed=0`이어야 정상**입니다. 변경이 나오면 적용하지 말고 diff를 먼저 확인합니다.

```bash
ansible-playbook playbooks/base.yml --check --diff --limit os-ctl2   # VIP 없는 노드부터 미리보기
ansible-playbook playbooks/base.yml --check --diff                   # 전체 미리보기
ansible-playbook playbooks/base.yml                                  # 적용
```

- 호스트명이 인벤토리와 다르면 실패만 합니다. 실제 변경은 `-e base_allow_hostname_change=true`일 때만 합니다. (Kolla 배포 후 변경 위험)
- 덮개 설정 drop-in이 바뀌어도 `systemd-logind`는 재시작하지 않습니다. 재부팅해야 적용됩니다.
- 일부 항목만 실행하려면 `--tags hostname|hosts|power|firewall|sysctl|chrony`를 씁니다. 항목별 설명과 변수는 [roles/base/README.md](ansible/roles/base/README.md)에 있습니다.

### 업링크 안정화·감시 (uplink)

Wi-Fi가 자주 끊기는 문제를 줄이고, 끊기면 스스로 다시 연결하며 알림을 보냅니다.

배경이 된 장애: Wi-Fi가 잠깐 흔들린 뒤(5GHz 비컨 손실, AP 밴드 스티어링) 재접속 중 4-way handshake가 끊기자, NetworkManager가 `need-auth` 상태로 들어가 데스크톱 세션의 인증 창 응답을 기다리며 멈췄습니다. 주말이라 응답할 사람이 없어 약 58시간 끊겼습니다. NM은 이 상태에서 스스로 빠져나오지 않지만, root가 `nmcli connection up`을 실행하면 저장된 비밀번호로 바로 다시 연결됩니다.

모든 노드(os-ctl1~3, os-cmp1)에 아래 세 role을 적용합니다.

| role (태그) | 하는 일 |
|---|---|
| `wifi` (`wifi`) | 현재 Wi-Fi 프로필에 `802-11-wireless.powersave 2`(절전 끔), `connection.autoconnect-retries 0`(무한 재시도)을 넣고, 지금 연결은 `iw`로 드라이버 절전만 바로 끕니다. NetworkManager 기본값 drop-in(`/etc/NetworkManager/conf.d/zz-wifi-powersave-off.conf`)도 둡니다. conf.d는 이름순으로 읽어 나중 파일이 이기므로, Ubuntu의 `default-wifi-powersave-on.conf`보다 뒤에 오도록 `zz-`로 시작합니다. 예전 이름 `99-wifi-powersave-off.conf`는 지웁니다 |
| `net_watchdog` (`watchdog`) | `net-watchdog.timer`가 1분마다 `uplink_if`로 `1.1.1.1`/`8.8.8.8`에 ping합니다. 연속 3회 실패하면 Wi-Fi 프로필만 다시 올리고(`nmcli connection up`), 끊긴 동안 5회마다 다시 시도합니다. `need-auth`로 멈춘 상태면 바로 재연결하고, 연결 진행 중이면 한 번은 기다렸다가 그래도 그대로면 재연결합니다. 복구되면 끊긴 시간, 복구 방법(워치독 재연결/NM 자체 복구), 끊겼을 때 NM 상태, Wi-Fi 이벤트 로그를 Slack 메시지(Block Kit)로 보냅니다. 끊김 알림은 보내지 않습니다(Alertmanager `HostUplinkDown` 담당). 1차 때 손으로 설치한 `wifi-recover`가 있으면 끄고 지웁니다 |
| `healthchecks` (`healthchecks`) | `healthchecks-ping.timer`가 1분마다 `https://hc-ping.com/<ping-key>/<호스트명>?create=1`로 핑합니다. 노드가 꺼졌거나 워치독이 복구하지 못하고 오래 끊긴 경우 healthchecks.io가 알립니다. API 키가 있으면 작업자 PC에서 Management API로 check의 Period 1분, Grace 5분, 알림 연결(모든 integration)을 설정합니다. 약 6분 동안 핑이 없으면 알리므로, 워치독이 3~4분 안에 고치는 짧은 끊김에는 알리지 않습니다. 1차 때 손으로 설치한 `heartbeat`(`HC_PING_URL`을 쓰는 것)가 있으면 끄고 지웁니다 |

- Wi-Fi 연결을 끊거나 NetworkManager를 재시작하는 태스크는 없습니다. 프로필 값은 다음 연결(또는 재부팅)부터 적용됩니다. Ansible 접속 경로가 Wi-Fi 위의 Tailscale이기 때문입니다.
- watchdog은 Wi-Fi 장치만 다시 연결합니다. `br-mgmt`·veth·VIP에는 손대지 않고 재부팅도 하지 않습니다. 로그는 `journalctl -u net-watchdog.service`로 봅니다.

비밀값은 Ansible Vault로 관리하고, `vars/vault.yml`은 암호화해도 커밋하지 않습니다.

```bash
cp vars/vault.example.yml vars/vault.yml       # Slack Webhook URL, healthchecks.io Ping key·API key 입력
ansible-vault encrypt vars/vault.yml           # 암호화 (vault 비밀번호 설정)
ansible-vault edit vars/vault.yml              # 값 수정

ansible-playbook playbooks/uplink.yml --ask-vault-pass --check --diff --limit os-ctl2   # 미리보기
ansible-playbook playbooks/uplink.yml --ask-vault-pass                                  # 적용
ansible-playbook playbooks/uplink.yml --ask-vault-pass --tags watchdog                  # 일부 role만
```

healthchecks.io에서 할 일:
1. **처음 적용하기 전에**, 1차 때 손으로 만든 `heartbeat`용 check를 삭제하거나 일시정지합니다. 플레이북이 노드의 `heartbeat.timer`를 지우면 그 check로 핑이 끊겨 down 알림이 갑니다.
2. Integrations에서 Slack을 먼저 연결합니다. 플레이북이 check에 모든 integration을 붙입니다.
3. Project Settings에서 Ping key를 `vault_healthchecks_ping_key`에, **read-write** API key를 `vault_healthchecks_api_key`에 넣습니다.
4. 적용하면 호스트명(`os-ctl1` 등)으로 check가 생기고 Period 1분, Grace 5분으로 설정됩니다. API key를 비워 두면 이 설정을 건너뛰므로, 화면에서 직접 바꿔야 합니다. 주기를 줄일 때는 플레이북을 먼저 적용하고 화면을 나중에 바꿉니다. (반대 순서면 그 사이 down 오알림) (자동 생성 기본값은 Period 1일이라 그대로 두면 하루 뒤에야 알립니다)

### NetworkManager 관리 제외 (nm_unmanaged)

OVS·Neutron·Nova가 만드는 장치와 컨트롤러의 veth pair를 NetworkManager가 건드리지 않게 `/etc/NetworkManager/conf.d/99-openstack.conf`를 관리합니다.

```bash
ansible-playbook playbooks/nm_unmanaged.yml --check --diff --limit os-ctl2   # 미리보기 (컨트롤러는 changed=0)
ansible-playbook playbooks/nm_unmanaged.yml                                  # 적용 (serial 1)
```

- 목록은 `group_vars/all.yml`의 `nm_unmanaged_common`(공통)과 그룹별 `nm_unmanaged_extra`(컨트롤러: `veth-neutron`, `veth-host`)를 합친 것입니다. 파일 내용은 손으로 만든 기존 파일과 글자까지 같게 만들어서, 컨트롤러는 `changed=0`이 정상입니다.
- `mgmt_if`, 물리 NIC(`mgmt_phys_if`), `dummy-mgmt`, `uplink_if`가 목록에(와일드카드 포함) 걸리면 실패로 멈춥니다. 이 장치가 unmanaged가 되면 관리망이나 업링크가 끊깁니다.
- 파일이 바뀐 노드만 `nmcli general reload conf`로 설정을 다시 읽습니다. NetworkManager 재시작과 연결 재활성화는 하지 않습니다.
- 컴퓨트의 예전 파일에 있던 `enp2s0`(쓰지 않는 두 번째 NIC)은 목록에서 뺐습니다. 처음 적용하면 컴퓨트만 changed가 나고, 이후 NetworkManager가 `enp2s0`을 관리합니다.
- NetworkManager는 conf.d 파일을 이름순으로 읽고 같은 키는 나중 파일이 이깁니다. 그래서 verify는 파일이 아니라 `NetworkManager --print-config`의 실제 적용 값을 비교합니다.

### veth pair 서비스 (veth_neutron)

컨트롤러의 `veth-neutron.service`를 코드로 관리합니다. 유닛 파일은 손으로 만든 기존 파일과 글자까지 같아서 `changed=0`이 정상입니다.

```bash
ansible-playbook playbooks/veth_neutron.yml --check --diff --limit os-ctl2         # 미리보기 (changed=0)
ansible-playbook playbooks/veth_neutron.yml                                        # 적용 (serial 1)
ansible-playbook playbooks/veth_neutron.yml -e veth_neutron_reattach=true --limit os-ctl2   # veth 다시 붙이기만
```

- 유닛은 `Type=oneshot`, `RemainAfterExit=yes`이고 `ExecStop`이 없습니다. 그래서 stop·restart해도 veth를 지우지 않습니다. `ExecStart`는 br-mgmt 대기 → pair가 없을 때만 생성 → `veth-host`를 br-mgmt에 꽂기 → 양쪽 링크 올리기 순서이고, 모두 멱등입니다. restart는 이미 맞는 상태에서는 아무것도 바꾸지 않습니다.
- 유닛 파일이 바뀐 노드만 `daemon-reload` 후 restart합니다.
- br-mgmt를 다시 활성화하면 브리지가 새로 만들어지면서 `veth-host`가 포트에서 빠질 수 있습니다. 이때는 `reattach.yml`(restart 후 master br-mgmt·양쪽 UP을 assert)을 씁니다. br-mgmt 프로필 작업에서 `include_role: name=veth_neutron tasks_from=reattach.yml`로 부릅니다.
- `veth-neutron`의 OVS `br-ex` 연결은 Kolla OVS가 맡습니다. verify가 `docker exec openvswitch_vswitchd ovs-vsctl port-to-br veth-neutron`으로 확인합니다.

### Cinder loopback direct I/O (cinder_loop_dio)

`/var/lib/cinder_data.img`를 붙이는 loop의 direct I/O(DIO)를 관리합니다. 대상 목록에 있는 노드는 켜고 재부팅해도 유지되게 하며, 목록에 없는 노드는 끕니다. **지금은 목록이 비어 있어 모든 노드가 DIO=0입니다.**

```bash
ansible-playbook playbooks/cinder_loop_dio.yml --check --diff --limit os-cmp1               # 미리보기
ansible-playbook playbooks/cinder_loop_dio.yml                                              # 적용 (serial 1)
ansible-playbook playbooks/cinder_loop_dio.yml -e cinder_loop_dio_apply_now=false           # 파일만, 다음 부팅부터
```

- loop는 손으로 만든 `cinder-loopback.service`가 붙입니다. 이 유닛은 그대로 두고 `cinder-loopback.service.d/10-direct-io.conf` drop-in의 `ExecStartPost`로 `/usr/local/sbin/cinder-loop-dio`를 실행합니다.
- DIO=0이면 loop가 이미지 파일을 페이지 캐시로 거쳐 써서, VM의 flush 한 번이 이미지 파일 전체 fsync(약 16ms)가 됩니다. 12/12·12/17 PG purge 장애에서 standby 리플레이가 이 flush를 기다리며 밀렸습니다.
- `losetup --direct-io=on`은 재부팅하면 사라집니다. 그래서 유닛에 붙여 부팅 때마다 다시 켭니다. 켜지 못해도 유닛은 실패로 만들지 않고(`-`), 플레이북의 점검에서 잡습니다.
- 서비스 restart는 하지 않습니다(loop·LVM을 다시 붙이면 VM 디스크가 끊깁니다). 지금 붙은 loop에는 `losetup --direct-io=on`을 바로 겁니다. 켜는 순간 loop 큐를 잠깐 비우므로 02:00 KST daily-pipeline 시간은 피합니다.
- 대상은 호스트 이름으로 고정합니다: `roles/cinder_loop_dio/defaults/main.yml`의 `cinder_loop_dio_hosts`. 12/17에 os-cmp1, os-ctl1을 넣었다가 12/18에 비웠습니다. `cinder-loopback.service`는 5대 모두에 있으므로 유닛 유무로 대상을 고르지 않습니다.
- 비운 이유(12/18 02:00 daily purge 측정):
  - flush는 싸졌습니다(os-ctl1 loop16 14.8→11.1ms).
  - 대신 write 1회가 NVMe 지연을 그대로 기다리게 됐습니다(0.30→8.4ms). loop 앞 dm-thin에 평균 1,340건이 줄 서서, dm 지연이 0.66ms에서 190ms가 됐습니다.
  - 같은 시각 DIO=0인 os-cmp2는 1.26ms였습니다.
  - shared_buffers 1GB·bgwriter 상향으로 flush 횟수 자체가 3~4배 줄어 DIO의 이득이 작아졌습니다.
- 목록에 없는 노드는 같은 플레이북이 되돌립니다: 지금 붙은 loop의 DIO를 0으로, 스크립트와 drop-in을 지우고 `daemon-reload`.
- 유닛이 없는 노드는 건너뜁니다. 마지막 점검에서 대상 노드는 loop마다 `/sys/block/<loop>/loop/dio`=1·drop-in 읽힘, 그 밖 노드는 dio=0·drop-in 없음을 확인합니다.

### 컴퓨트 관리망 브리지 (mgmt_bridge)

컴퓨트의 IP를 물리 NIC `enp3s0`에서 `br-mgmt` 브리지로 옮깁니다. NetworkManager는 랜선이 빠지면 그 NIC의 IP를 지우는데, 그러면 컴퓨트 안에서 끝나는 iSCSI 볼륨 연결까지 끊기고 120초 뒤 VM에 디스크 I/O 에러가 납니다.

```bash
ansible-playbook playbooks/mgmt_bridge.yml --check                              # 상태 확인 (바꾸지 않음)
ansible-playbook playbooks/mgmt_bridge.yml -e mgmt_bridge_allow_switch=true     # 전환
```

- `-e mgmt_bridge_allow_switch=true`가 없으면 전환하지 않고 안내만 합니다. 전환 전에 볼륨을 쓰는 VM을 끕니다.
- 브리지 프로필(`br-mgmt`, `br-mgmt-keep`, `br-mgmt-uplink`)을 꺼진 상태로 만들고, 브리지에 같은 IP를 먼저 올린 뒤 `enp3s0`을 꽂습니다. 그래서 자기 IP가 사라지는 순간이 없습니다.
- 전환 뒤 컨트롤러로 ping이 안 되면 기존 `mgmt` 프로필로 되돌립니다. `mgmt`는 지우지 않고 부팅 시 자동 연결만 끕니다. 손으로 되돌리는 명령은 플레이북 상단 주석에 있습니다.
- 컴퓨트의 `/etc/kolla`에 `enp3s0`이라는 이름이 있으면 멈춥니다. kolla-ansible 배포 호스트의 `globals.yml`·인벤토리에서 컴퓨트의 `network_interface`도 `br-mgmt`로 맞춰야 다음 배포가 IP를 찾습니다. (`neutron_external_interface`는 바꾸지 않습니다)

### 외부망 NAT (nat)

컨트롤러 3대에 외부망(`10.20.0.0/24`) → `wlo1` MASQUERADE와 부팅 시 복원을 맞춥니다. NAT VIP가 어느 노드로 넘어가도 NAT이 되게 하기 위해서입니다.

```bash
ansible-playbook playbooks/nat.yml --check --diff --limit os-ctl2   # 미리보기
ansible-playbook playbooks/nat.yml                                  # 적용 (serial 1)
```

- `iptables-persistent`가 이미 설치된 노드는 설정을 건드리지 않습니다. 새로 설치할 때만 자동 저장을 끄고 설치합니다. 이때 ufw와 충돌해 ufw가 제거될 수 있습니다.
- `netfilter-persistent`는 부팅 때 켜지도록 enable만 하고, 시작·재시작은 하지 않습니다.
- 실행 중인 MASQUERADE 규칙은 이미 있으면 그대로 두고, 없을 때만 추가합니다.
- `/etc/iptables/rules.v4`를 MASQUERADE 한 줄과 ACCEPT 기본 정책만 담은 관리 파일로 바꿉니다. 원래 파일은 같은 폴더에 백업으로 남습니다. 실행 중 규칙은 건드리지 않으므로 바뀐 파일은 다음 부팅 때 반영됩니다. 그래서 처음 적용할 때 나오는 changed는 이 파일 하나뿐이어야 정상입니다.
- **하지 않는 것:** `netfilter-persistent reload`·`restart`(테이블을 비우고 파일로 다시 채워 tailscaled 규칙이 사라짐), `iptables-save`로 파일 저장(그 순간의 Tailscale·Neutron 규칙까지 파일에 굳음).
- 나중에 VM → 관리망 차단 규칙을 넣을 때: `bridge-nf-call-iptables=1`이라 FORWARD에 목적지만 보는 DROP을 걸면 브리지만 되는 외부망 트래픽까지 막힙니다. `physdev` 조건으로 브리지 트래픽을 구분해야 합니다.

### NAT VIP keepalived (keepalived)

외부망 게이트웨이 `10.20.0.1`을 keepalived로 컨트롤러 사이에서 옮깁니다. 전에는 ctl1의 NetworkManager 프로필에 고정 주소로 넣어 두어서, ctl1의 Wi-Fi가 끊기면 외부망 VM이 모두 인터넷에 못 나갔습니다.

```bash
ansible-playbook playbooks/keepalived.yml --ask-vault-pass --check --diff   # 미리보기
ansible-playbook playbooks/keepalived.yml --ask-vault-pass                  # 적용
```

- 적용 전에 `vars/vault.yml`에 `vault_keepalived_auth_pass`(영문·숫자 8자, 컨트롤러 공통)를 넣습니다. 비어 있으면 멈춥니다.
- `serial: 1`과 inventory 순서로 **지금 VIP를 가진 ctl1부터** 한 대씩 적용합니다. 다른 노드가 먼저 켜지면 상대가 없어 MASTER가 되므로, VIP가 두 대에 동시에 뜹니다. `--limit`으로 ctl2·ctl3만 먼저 돌리지 않습니다.
- VRRP 광고는 관리망 유니캐스트로 주고받고, VRID는 52입니다. Kolla keepalived가 같은 VRID를 쓰고 있으면 멈춥니다.
- 5초마다 이 노드가 게이트웨이 역할을 할 수 있는지 봅니다. `ip_forward`가 1인지, MASQUERADE 규칙이 있는지 확인한 뒤 `wlo1`로 `1.1.1.1`/`8.8.8.8`에 ping합니다. 3회 연속 실패하면 FAULT가 되어 VIP를 내려놓거나 받지 않습니다. iptables 잠금을 2초 안에 못 얻은 회차는 규칙 확인을 건너뛰고 ping으로 판단합니다(잠깐의 잠금 때문에 VIP가 넘어가지 않게). `nopreempt`라서 원래 노드가 돌아와도 VIP를 다시 뺏지 않습니다.
- VIP를 가져간 노드가 Slack으로 알립니다(`vault_slack_webhook_url`). 상태는 `/run/nat-vip.state`, 로그는 `journalctl -t nat-vip -u keepalived`로 봅니다.
- keepalived가 MASTER나 BACKUP으로 자리잡은 뒤에, `br-mgmt` 프로필에 남은 고정 VIP를 **프로필에서만** 지웁니다. 지금 떠 있는 주소는 keepalived가 이어받고, `br-mgmt`를 다시 올리지 않습니다.
- 점검 실패 이유는 `journalctl -t nat-vip`에 `check: ip_forward=0`, `check: MASQUERADE missing`으로 남습니다. MASQUERADE 규칙은 nat 플레이북이 만듭니다.

### 점검 (verify)

```bash
ansible-playbook playbooks/verify.yml                         # 전체 노드 점검
ansible-playbook playbooks/verify.yml --limit controllers     # 컨트롤러만
ansible-playbook playbooks/verify.yml --limit os-cmp1         # 특정 호스트만
ansible-playbook playbooks/verify.yml -v                      # 명령 출력까지 자세히
```

### 실행 전 검사

```bash
ansible-playbook playbooks/verify.yml --syntax-check          # 문법 검사
ansible-playbook playbooks/verify.yml --list-tasks            # 실행할 태스크 목록
ansible-playbook playbooks/verify.yml --list-hosts            # 대상 호스트 목록
```

### 결과 읽기

- `ok`는 통과, `failed`는 실패, `skipping`은 대상이 아니라서 건너뛴 태스크입니다.
- 실패하면 assert의 `fail_msg`에 실제 값이 출력됩니다. (예: `net.ipv4.ip_forward = 0`)
- 마지막 `PLAY RECAP`에서 호스트별로 `failed=0`인지 확인합니다.
- 하나라도 실패하면 종료 코드가 0이 아니므로 스크립트에서 `&&`로 이어 쓸 수 있습니다.
- 실패한 호스트는 그 지점에서 점검이 멈춥니다. 원인을 고친 뒤 다시 실행합니다.

`verify.yml`은 vault 비밀번호가 필요 없습니다. uplink를 아직 적용하지 않은 노드는 `verify_uplink` 항목에서, keepalived를 아직 적용하지 않은 컨트롤러는 `verify_network`의 keepalived 항목에서, nat를 아직 적용하지 않은 컨트롤러는 rules.v4의 Tailscale 규칙 항목에서 실패합니다.

Tailscale 설정도 코드로 바꾸지 않고 점검만 합니다(Ansible 접속 경로라서). 노드는 다른 노드가 광고하는 경로를 받지 않아야(`accept-routes` 끔) 관리망·외부망 트래픽이 Tailscale로 새지 않습니다. 자동 업데이트는 켜 둔 상태라 점검하지 않습니다.

컨트롤러의 `br-mgmt`·`br-mgmt-uplink` NetworkManager 프로필은 코드로 관리하지 않고 점검만 합니다. 프로필을 다시 활성화하면 관리망·외부망 IP, VIP, veth 포트가 한꺼번에 흔들리기 때문입니다. 점검에 실패하면 `nmcli connection modify`로 저장값만 고치고, 실제 반영은 다음 재부팅 때 확인합니다.

`verify.yml`은 조회만 하고 시스템을 바꾸지 않으므로 언제 실행해도 안전합니다. 네트워크 설정을 바꾼 직후, 노드를 재부팅한 뒤, kolla-ansible 배포 전에 실행하는 것을 권장합니다.
