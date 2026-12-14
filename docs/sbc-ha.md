# ROCK 3B / Cubie A5E の HA 導入計画

## Phase 0 · 現状

固定 nixpkgs は `a349d4b3ce421fa2a68b233bf13609665ebf0884`。Corosync 3.1.9、Pacemaker 3.0.1、QDevice / QNetd 3.0.4、Resource Agents 4.10.0、DRBD ユーザー空間ツール 9.34.0 を確認した。Pacemaker の OCF パスには `IPaddr2`、`Filesystem`、`ocf:linbit:drbd` がある。固定 nixpkgs に `sbd`、`fence-agents`、`drbd-reactor`、`pcs`、`crmsh` のトップレベル属性はない。

2026-12-14 の読み取り専用 SSH 調査。SBC の NVMe は全容量を単一の ext4 ルートパーティションで使用している。空きはルート FS 内の値。

| ホスト | LAN | ルート空き | MemAvailable | Watchdog |
| --- | --- | ---: | ---: | --- |
| ROCK 3B | `end0` / `192.168.11.101` | 169 GiB | 6269 MiB | DesignWare、inactive、nowayout=0 |
| Cubie A5E | `end1` / `192.168.11.103` | 209 GiB | 1435 MiB | sunxi-wdt、active、nowayout=0 |
| Ryzen | `enp39s0` / `192.168.11.201` | 201 GiB（RAID1） | 13828 MiB | SP5100 TCO、inactive、nowayout=0 |

全台の稼働カーネルは 7.3.8 で、搭載 DRBD モジュールは 8.4.11。固定 nixpkgs に外部モジュール 9.3.4 がある。各 SBC 向けパッチを含むカーネルと同じ ABI でビルドしてロードし、同期と復旧を確認する必要がある。調査端末の名前解決では各ホストの WARP IP が返るため、クラスタ設定には LAN IP を指定する。

| サービス | 現状と移行候補 |
| --- | --- |
| Forgejo | ROCK の `/srv/forgejo`。SQLite WAL、リポジトリ、LFS、アプリの秘密鍵と Git SSH ホスト鍵を同じ単位で複製する。secrets unit と `.migration-ready` も移行時に確認する。`/var/backup/forgejo` の 03:30 dump と 30 日保持を維持する。Ryzen の Forgejo unit は調査時 inactive。 |
| Grafana | ROCK のローカル DB と SOPS 管理のキー。ダッシュボードと datasource は Nix でプロビジョニングされ、接続先はローカル Prometheus、Tempo、CI 履歴。DB の複製は接続先と復旧範囲の決定後に判断する。 |
| Prometheus | ROCK のローカル TSDB。保持上限は 15 日と 2 GB。将来両ノードで起動する場合も TSDB は独立運用。 |
| Tempo / OTel | ROCK の `/var/lib/tempo` に WAL とトレース。OTel は ROCK の LAN IP の 4318 からローカル Tempo に転送。Tempo データの冗長化は保留。 |
| Nix CI 履歴 | HTTP サービスが Tempo に問い合わせる構成で、履歴サービス自身に永続データはない。履歴の冗長化は Tempo または代替の永続化先に依存する。 |

ROCK での cgroup の `MemoryCurrent` / `MemoryPeak` は Forgejo が約 1646 / 2345 MiB、Grafana が 234 / 294 MiB、Prometheus が 83 / 122 MiB、Tempo が 137 / 423 MiB、OTel が 116 / 129 MiB、CI 履歴が 43 / 60 MiB。Forgejo の同日の `memory.stat` は匿名メモリ 176 MiB、ファイル 1428 MiB。ファイルキャッシュの比率が高いため、この数字だけで Cubie の必要容量は決められない。初期の本番 CIB では Forgejo の Cubie 配置を禁止する。隔離した Cubie で clone / push / LFS / Runner 接続時の匿名メモリ、キャッシュ、PSI、swap、I/O 遅延を測定し、OS の予約枠を引いた容量を Pacemaker の utilization に設定する。データ実使用量と dump の復元可否も権限のある作業枠で確認する。

## Phase 1 · クラスタ基盤

既存の NixOS モジュールを使い、QDevice 対応の Corosync 設定と QNetd unit を追加した。両 SBC がそれぞれ 1 票、QNetd が 1 票を仲裁する。初回は両 SBC の参加を待つ。正常な 2 台は Ryzen が停止しても 2 票で継続できる。単独の SBC は QNetd の票が必要。FFSplit の最終同点判定は最低 nodeid を使う。クォーラムとフェンス完了はそれぞれ検証する。[Pacemaker Explained](https://clusterlabs.org/projects/pacemaker/doc/3.0/Pacemaker_Explained/html/)

Pacemaker を選ぶ理由は、ステートレスサービスと将来の DRBD リソースの両方で、配置、依存順序、容量、監視とフェンシングを一つの CIB で管理できるため。DRBD Reactor の promoter は、DRBD quorum と systemd unit 群で完結するサービスに向く。同一リソースの制御は一方に統一する。[DRBD Reactor promoter](https://github.com/LINBIT/drbd-reactor/blob/master/doc/promoter.md)

### 承認後の実機構築

Ryzen では `homelab.ha.witness.enable`、両 SBC では `homelab.ha.member.enable` をホスト設定で有効にしている。DHCP 予約、各 LAN インターフェース、SBC 間 UDP 5405 と SBC から Ryzen への TCP 5403 を確認して、Ryzen、ROCK 3B、Cubie A5E の順に適用する。適用直後に鍵や NSS DB が未作成の場合、対応する HA unit は起動に失敗するため、初期化後に以下の手順で起動する。

1. 一方の SBC で `corosync-keygen` を実行する。同じ `/etc/corosync/authkey` をもう一方へ所有者 root・モード 0400 で安全に転送する。
2. Ryzen で `corosync-qnetd-certutil -i` を実行する。`/etc/corosync/qnetd/nssdb/qnetd-cacert.crt` を両 SBC に渡し、各 SBC で `corosync-qdevice-net-certutil -i -c <CA>` を実行する。
3. 一方の SBC で `corosync-qdevice-net-certutil -r -n sbc-ha` を実行する。`/etc/corosync/qdevice/net/nssdb/qdevice-net-node.crq` を Ryzen に渡し、`corosync-qnetd-certutil -s -n sbc-ha -c <要求ファイル>` で署名する。
4. Ryzen の `/etc/corosync/qnetd/nssdb/cluster-sbc-ha.crt` を要求元に戻し、`corosync-qdevice-net-certutil -M -c <署名済み証明書>` を実行する。生成した `/etc/corosync/qdevice/net/nssdb/qdevice-net-node.p12` をもう一方に安全に渡し、`corosync-qdevice-net-certutil -m -c <PKCS#12>` を実行する。秘密鍵を含む転送用ファイルは一時領域から取り除く。
5. Ryzen で `systemctl restart corosync-qnetd`、各 SBC で `systemctl start pacemaker` と `systemctl restart corosync-qdevice` を実行する。`corosync-quorumtool -s`、`corosync-qdevice-tool -sv`、`crm_mon -1` で TLS、2 メンバー、計 3 票と空のリソース一覧を確認する。続けて Forgejo の HTTPS・Git SSH、Runner の接続、Grafana の応答を確認する。

鍵と NSS DB は Nix Store 外で管理する。リポジトリに共有鍵を置く場合は既存の SOPS 方式で暗号化する。QNetd の CA は暗号化バックアップを用意する。HA デーモンの定義更新は、クォーラムを確認しながら計画作業で反映する。

## Phase 2 · ステートレスの VIP 試験

`nix build path:.#checks.x86_64-linux.sbc-ha --no-link -L` で隔離 VM テストを実行する。相互 TLS の QDevice / QNetd、`IPaddr2`、Pacemaker が起動する HTTP unit を使う。VIP と HTTP をグループ化し、配置優先度 100 と stickiness 200 で復帰直後の移動を抑制する。STONITH 無効化は隔離 VM のステートレス試験に限定する。

### 実機での確認

1. 試験用 VIP は `192.168.11.231/24`。DHCP の配布範囲外で、静的割り当てとの重複がないことを確認する。適用すると両 SBC に `ha-probe.service` と `/etc/pacemaker/ha-probe.xml` が配置される。HTTP は VIP の TCP 18080 にバインドし、LAN インターフェースのファイアウォールは Ryzen からの接続を許可する。
2. Pacemaker から両 SBC を個別にフェンスできることを、停止可能な作業枠で確認する。PoE 方式ではポートと給電先の対応を確認し、ポート切断時に対象 SBC の電源が確実に落ちることを確認する。`crm_mon -1` とフェンス履歴を確認し、両 SBC が復帰してから次へ進む。`stonith-enabled=true` と `no-quorum-policy=stop` を使用する。[Pacemaker のフェンシング](https://clusterlabs.org/projects/pacemaker/doc/3.0/Pacemaker_Explained/html/fencing.html)
3. 現行 CIB を保存し、shadow CIB で XML の差分と `crm_verify`、`crm_simulate` の結果を確認する。実 CIB には `sudo cibadmin --modify --scope configuration --xml-file /etc/pacemaker/ha-probe.xml` で停止状態のグループを追加する。配置と失敗履歴は Pacemaker に委ね、CIB の更新は NixOS の activation から独立させる。
4. `sudo crm_resource --resource probe --meta --set-parameter target-role --parameter-value Started` で開始する。Ryzen から `curl --noproxy '*' --fail --max-time 3 http://<VIP>:18080/` を実行し、応答のホスト名と `crm_mon -1` の配置が一致することを確認する。
5. 承認済みの作業枠で、計画移動はノードの standby と復帰、障害はプロセス異常終了、各 SBC の停止、クラスタ通信の分断を個別に確認する。VIP が常に一方にだけ存在し、フェンスが必要な場合は成功後に引き継ぐことを確認する。フェンシングしたノードが復帰しても、HTTP は現在のノードで応答し続けることを確認する。
6. 終了時は手順 4 の `Started` を `Stopped` に替えて実行し、両 SBC から VIP が外れ、HTTP unit が停止したことを確認する。撤去する場合は probe の制約とグループを CIB から削除した後に、両 SBC の `homelab.ha.probe.address` を解除する。

### Diskless SBD の試験

`nix build path:.#checks.x86_64-linux.sbc-ha-sbd --no-link -L` で、Watchdog を仮想化した VM の自己フェンスと、旧所有者の停止後の VIP 引き継ぎを検証する。ROCK と Cubie のホスト設定で SBD を有効にしている。実機への適用は両 SBC の再起動を許容できる作業枠で行う。

1. クラスタのリソース数が 0 であることと、両 SBC にコンソールからアクセスできることを確認する。保守作業に入る前に、同じコミットの両ホスト構成をビルドしておく。SBD は `/dev/watchdog0` に 16 秒を要求し、systemd の実行時 Watchdog を解除する。Corosync の QDevice 同期タイムアウトは 12 秒になる。
2. 承認済みの作業枠で両 SBC のクラスタスタックを停止し、両方に設定を適用してからクラスタスタックを起動する。片方だけ旧設定で動く状態で CIB のフェンシングプロパティを更新しない。両側で `systemctl is-active sbd pacemaker corosync corosync-qdevice`、`corosync-quorumtool -s`、`cat /sys/class/watchdog/watchdog0/timeout` を確認する。SBD が両側で起動済み、2 ノード・3 票で、Watchdog の実効値が ROCK で 22 秒、Cubie で 16 秒であることを確認する。
3. CIB をバックアップし、`stonith-enabled=true`、`no-quorum-policy=stop` を確認する。Watchdog の実効値を基準に `sudo crm_attribute --type crm_config --name stonith-timeout --update 65s`、`sudo crm_attribute --type crm_config --name stonith-watchdog-timeout --update 50s` の順に設定する。SBD は起動時に 60 秒待つため、先に再起動した側の Pacemaker がフェンス完了通知より早く再参加することを防げる。
4. 対象機で `cat /proc/sys/kernel/random/boot_id` を控え、ROCK から `sudo stonith_admin --reboot cubiea5e` を実行する。`sudo stonith_admin --history cubiea5e` でフェンス成功を確認し、Cubie で boot ID が変わり、`crm_mon -1` で両ノードが Online、`corosync-quorumtool -s` で 3 票になったことを確認する。その後に同じ試験を Cubie から ROCK に対して行う。どちらかが失敗した場合は HTTP グループを停止状態に保つ。

SBD を取り外す場合は、SBD が動作中の状態で管理対象を停止し、先に `sudo crm_attribute --type crm_config --name stonith-watchdog-timeout --update 0` をクラスタに反映する。その後に両 SBC のクラスタを停止して構成を戻す。正のタイムアウトが CIB に残った状態で SBD が見つからない場合、Pacemaker は起動を中断する。

[SUSE の diskless SBD タイムアウトとフェンシング試験](https://documentation.suse.com/en-us/sle-ha/15-SP7/html/SLE-HA-all/cha-ha-storage-protect.html)

## Phase 3 · フェンシングと DRBD

| 方式 | 現状と検証 |
| --- | --- |
| Watchdog / SBD | Phase 2 で両 SBC のフェンス成功を確認済み。稼働中の watchdog は ROCK が 22 秒、Cubie が 16 秒。QDevice の同期タイムアウトは 12 秒。フェンス完了を待って再参加するため、SBD の起動を 60 秒遅延させる。 |
| PoE / 外部電源 | ROCK の給電元はアンマネージドの TP-Link LS105GP、Cubie は USB 電源。現状どちらも遠隔電源制御を利用できない。管理型電源を導入する場合は給電先と制御経路の独立性、OFF の確認、再投入後の復帰を実測する。 |
| DRBD quorum | 書き込みを守る独立の条件。Ryzen のディスクレス第三票と、最新データを持つノードの判定を検証し、Pacemaker のクォーラムと STONITH 成功を併せて昇格条件とする。 |

[TP-Link LS105GP](https://static.tp-link.com/upload/psti/Statements%20of%20PSTI%20Compliance_TP_Link%28LS105GP%29.pdf) · [Linux sunxi Watchdog](https://github.com/torvalds/linux/blob/master/drivers/watchdog/sunxi_wdt.c) · [SUSE Diskless SBD と QDevice](https://documentation.suse.com/en-us/sle-ha/15-SP7/html/SLE-HA-all/cha-ha-qdevice.html) · [LINBIT DRBD 9](https://linbit.com/drbd-user-guide/drbd-guide-9_0-en/)

DRBD 9 を VM と承認済みの独立テスト領域で検証する。実機には専用領域が必要。Protocol C、単一 Primary、`auto-promote no`、DRBD quorum と quorum 喪失時の I/O エラーを候補に、昇格 → マウント → アプリケーション → VIP、停止は逆順とする。計画停止、サービス終了・応答停止、片ノード断、LAN 分断、ディスク異常、同期の失敗・途中、Ryzen 断、再参加、ROCK の起動失敗を個別に試す。応答停止はアプリのヘルスチェックで検出し、停止不能時はフェンス完了を待つ。古いコピーの昇格、二重マウント、二重書き込みを防げたことと、復帰・再同期を確認する。Corosync と DRBD の勝者が別々の場合は両条件を満たすノードが現れるまで停止する。

### Phase 3 の VM 試験

```sh
nix build .#checks.x86_64-linux.sbc-ha-drbd --no-link -L
```

ROCK と Cubie に 160 MiB の使い捨て仮想ディスク（DRBD 領域は 128 MiB）を割り当て、Ryzen 相当の VM はディスクレスの DRBD ピアと QNetd を兼ねる。Corosync と DRBD は独立して票を判定する。初回同期後のマーカーの読み戻し、二重昇格・マウントの拒否、DRBD の通信分断時の I/O エラー、古いコピーの昇格拒否と再同期を検査する。Pacemaker の CIB では `ocf:linbit:drbd` の Promoted ロールに `Filesystem` と systemd の試験サービスを従属させ、standby で移動させる。強制昇格とフォーマットは VM 内での新規ボリューム作成時に限る。

実機試験は、各ノードのカーネルと同じ ABI 向けの DRBD 9 モジュールをビルドし、両 SBC に専用のテストブロックデバイスを用意してから行う。既存の NVMe はルートファイルシステムが使用している。空の外付けディスクを使う場合は、同容量のテスト領域を両 SBC に用意し、承認済みの `/dev/disk/by-id/` を指定する。モジュールの実ロード、両方向のフェンス後の引き継ぎ、Corosync・DRBD の独立した分断、再同期中とストレージ異常時の停止判断を実機で確認してから、既存データの移行へ進む。

### Phase 3 の実機試験

試験用リソースは `phase3`、レプリケーションポートは LAN 上の TCP 7789、データ領域は 128 MiB。Ryzen はディスクレス。NixOS 適用後に DRBD 9 のロードを全台で確認し、リソースの起動と CIB の登録は手動で行う。

| ノード | 初期化前のファイルシステム UUID | DRBD が使うパーティション |
| --- | --- | --- |
| ROCK | `60A23465A2344238` | `/dev/disk/by-id/usb-PTK_C30_0701114045D74E59-0:0-part1` |
| Cubie | `9F30-F9CD` | `/dev/disk/by-id/usb-BUFFALO_USB_Flash_Disk_0718321F37B09B67-0:0-part1` |

1. NixOS を各機に適用し、各機で `modinfo -F version drbd` が `9.3.4` を返すことを確認する。`sudo modprobe drbd` の後、`cat /sys/module/drbd/version` も同じバージョンであることを確認する。各機で `sudo drbdadm dump phase3` を確認し、両 SBC の `sudo crm_mon -1` で Online とクォーラムを確認する。
2. 初期化は承認済みの USB パーティションだけを対象にする。各 SBC で `readlink -e /dev/disk/by-uuid/<UUID>` と上表のパスを解決し、同じ USB パーティションを指していて未マウントであることを `lsblk` で確認する。次に各 SBC で `sudo wipefs --all <表の by-id パス>`、`sudo drbdadm create-md phase3` の順に実行する。初期化後の識別には上表の by-id を使う。
3. 全台で `sudo drbdadm up phase3` を実行し、`sudo drbdadm status phase3` で全ピアの接続を確認する。新規作成時のみ ROCK で `sudo drbdadm primary --force phase3` を実行する。両 SBC が `UpToDate` になってから ROCK で `sudo mkfs.ext4 /dev/drbd0` と `sudo mkdir -p /mnt/phase3` を実行し、マウントして試験マーカーを書き、アンマウント後に `sudo drbdadm secondary phase3` を実行する。
4. Pacemaker で制御を始める前に、両 SBC で順に Pacemaker を再起動して、新しいユニットの OCF 用環境を読み込ませる。各回で両 SBC が Online に戻るのを待つ。Phase 2 の試験リソースを起動中なら先に停止する。両 SBC が Secondary でマウントされていないことを確認してから、ROCK で `sudo cibadmin --modify --scope configuration --xml-file /etc/pacemaker/ha-drbd-test.xml` と `sudo crm_verify -L` を実行する。登録すると試験リソースが起動する。
5. まず standby による切り替えで `crm_mon -1`、`drbdadm status phase3`、`findmnt -M /mnt/phase3` とマーカーを照合する。続いて、転送元がフェンス完了するまで転送先がマウントしないことを両方向で確認する。フェンス、分断、同期中の切り替えは個別に試す。

## Phase 4・5 · 移行と運用

- Forgejo を最初のステートフル候補にする。両ノードの同一バージョン、UID/GID、マウント条件、秘密情報、SSH ホスト鍵、dump 復元を確認する。通常の `wantedBy`、timer、依存 unit、SOPS の restartUnits、activation の再起動から起動されないよう構成する。DB スキーマ更新の前後互換性を確認し、旧バイナリとの互換性がない場合はバックアップからのデータ復元を用意する。
- Forgejo の LAN VIP を Runner の HTTP 接続先と Git SSH の安定した接続先の候補にする。公開 `git.floating-gate.com` は既存の HTTPS と Tunnel の `/ssh` を維持し、VIP を上流にする。Tunnel Replica から同じ VIP への到達を確認する。WARP Mesh はホスト別 IP のためプライベートルートか SSH プロキシで VIP を到達可能にする。LAN DNS は VIP に名前を付けるために使う。DNS の切替時間は TTL に左右される。
- Grafana は別 VIP かプロキシを検討する。Prometheus はローカルで独立運用し、ステートレスな OTel 収集口は転送先と重複処理が決まれば同時稼働を検討する。Tempo と履歴は当面 ROCK に置く。
- `crm_mon --output-as=xml`、`corosync-quorumtool`、`drbdsetup status --json` からノード、クォーラム、配置、リソースの稼働状態、DRBD ロール・接続・同期残量を取得し、既存 exporter または node exporter の textfile collector へ統合する。フェイルオーバーは Pacemaker のイベントから計数し、復旧時間は Ryzen 側でも VIP 応答の停止から再開までを計測する。計画停止、フェンス、バックアップ復元、CIB と NixOS のロールバック手順も整備する。

## 障害シナリオと合格条件

| ケース | 期待する動作 | 検証先 |
| --- | --- | --- |
| 正常稼働 | VM では ROCK が VIP と HTTP を持ち、Cubie は待機。本番ではサービスごとの優先度と容量に従う | Phase 2 VM、Phase 4 実機 |
| プロセス異常終了 / 応答停止 | 異常終了後に再起動。応答停止時はサービス固有のヘルスチェックで検出して復旧 | Phase 2 VM はプロセス異常終了、応答停止は Phase 4 |
| ROCK 停止 / Cubie 停止 | 残存側が配置条件を満たすリソースを引き継ぐ。本番ではフェンス成功と必要なデータクォーラムを待つ | Phase 2 VM、Phase 3 実機 |
| Ryzen 停止 | SBC 同士が通信できるなら稼働継続 | Phase 2 VM |
| LAN 分断 | QNetd が片側に投票。DRBD 使用時は両クォーラムとフェンス結果で起動を制限 | Phase 2 VM、Phase 3 実機 |
| クォーラム喪失 | 管理リソースを停止し、VIP を外す | Phase 2 VM |
| ホスト復帰 / 起動失敗 | 復帰後に再参加し、稼働中リソースは可能ならその場に維持。再同期中のコピーで昇格しない。再起動失敗時もフェンス結果に従う | Phase 2 VM は再参加、Phase 3 実機は同期と起動失敗 |
| ストレージ障害 / 同期不良 | 最新コピーを確認できない場合は昇格を禁止 | Phase 3 |
| リソース不足 | 利用可能量を超える場合は低優先度リソースを起動しない | Phase 4 |
| NixOS 更新 | Pacemaker 管理下の unit の定義変更で activation がリソースを勝手に再起動しない | Phase 2 VM |
| 既存サービス | 承認済みの導入前後で Forgejo HTTPS / SSH、Runner、監視、既存公開経路を確認 | Phase 1 実機 |
