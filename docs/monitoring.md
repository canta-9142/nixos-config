# ノード監視

`rock3b`、`ryzen`、`cubiea5e` の各ノードで独立した Prometheus が稼働し、3台の Node Exporter を30秒間隔、Ryzen の `nix-ci` / `nix-exporter` を5秒間隔で収集する。時系列は各ノードのローカル TSDB に保存し、保持期間は15日、保持サイズの上限は2 GBとする。

各ノード上のローカル Exporter はループバック経由で収集し、他ノードの Exporter は LAN インターフェース経由でピア2台からの接続を許可する。LAN アドレスを変更するときは、該当する収集先とファイアウォールの設定を更新する。

## Homelab Display 向け API（VIP）

3台とも Prometheus は `127.0.0.1:9090` 限定のまま、Caddy の TCP 9092 で固定クエリ専用の `/display/v1/nodes` と `/display/v1/ci` を提供する。Pacemaker の `prometheus-origin`（`/etc/pacemaker/prometheus.xml`、優先ノード `rock3b`）が VIP `192.168.11.235` を管理し、Grafana の専用 VIP（`192.168.11.233`、`rock3b` / `ryzen` のみ）とは分離する。

```console
sudo cibadmin --modify --scope configuration --xml-file /etc/pacemaker/prometheus.xml
sudo crm_resource --resource prometheus-origin --meta --set-parameter target-role --parameter-value Started
```

## Grafana を開く

既存の Cloudflare Tunnel `rock3b-homelab` が `telem.floating-gate.com` を ROCK の `http://127.0.0.1:3001` に転送する。DNS レコードを作成し直す場合は、Cloudflare の管理用証明書がある端末で次を実行する。

```console
cloudflared tunnel route dns rock3b-homelab telem.floating-gate.com
```

3台に設定を適用した後、ブラウザーで [Grafana](https://telem.floating-gate.com/) を開き、`admin` でログインする。初期パスワードを取り出すには、SOPS の復号鍵がある Wayland セッションで次を実行する。

```console
nix develop -c sops decrypt --extract '["grafana_admin_password"]' secrets/rock3b-grafana.yaml | wl-copy --trim-newline
```

Grafana は初回起動時にこのパスワードで管理者を作成する。作成後のパスワード変更は Grafana 側で行う。ROCK での復号には管理用 SSH の Ed25519 ホスト鍵を使用する。OS の再インストールなどでこの鍵を変更する場合は、`.sops.yaml` の ROCK 用の受信者を更新し、管理用の SOPS 鍵で `sops updatekeys secrets/rock3b-grafana.yaml` を実行する。

## 収集を確認する

Grafana で **Node overview** を開き、`rock3b`、`ryzen`、`cubiea5e` がすべて **Up** になることを確認する。詳細は Explore で `up{job="node"}` を実行する。

ROCK で Prometheus の API から収集状況も確認できる。

```console
curl -fsS http://127.0.0.1:9090/api/v1/targets
```

## Nix CI のビルドを確認する

Grafana の **Nix CI** ダッシュボードに、Forgejo の `build-and-publish` と `update-lock` のビルド工程が出る。**実行中の CI** では run、job、計測中のコマンド、Nix が開始を報告した derivation と経過時間を確認できる。右側の **Ryzen の稼働ビルド数** は `nix-exporter` によるホスト全体の観測値。CI 以外からのビルドも含む。

**完了した CI と前回成功比** では、Job 全体と各工程を、同じリポジトリ・Job で今回の開始前に完了した直近の成功と比較する。正の差分は前回より時間がかかったことを示す。比較対象の成功や対応する工程が Tempo にない場合は `—` を表示する。表示期間より前の成功も、Tempo の保持期間内なら比較対象になる。

**Run / Attempt** から今回のトレースを、**前回比** から今回と前回のトレースを横並びで開ける。`nix flake check`、`nix build`、署名済み出力の公開・検証と、観測したビルド・ダウンロードをタイムラインで確認できる。再試行で同じ工程を複数回実行した場合、重なった時間を一度だけ数え、試行間の空き時間は除く。CI の計測は checkout 完了後に始まる。導入前の run はダッシュボード上部の **Forgejo Actions** から確認できる。

**Derivation** 列のリンクから、選んだ工程で今回と前回成功に観測したストア名・パス・実ビルド時間を比較できる。ビルド span の `.drv` とキャッシュ取得 span の出力パスは、ハッシュと `.drv` 拡張子を除いたストア名で照合する。「同名のキャッシュ取得 → 実ビルド」は名前で対応した観測を示す。今回と前回で同名の `.drv` が1つずつあり、パスが異なる場合はハッシュ変更として表示する。終了が観測されなかった activity は集計から除く。

ライブ状態は Ryzen の Node Exporter 経由で5秒間隔で収集する。短い処理はトレースに記録されてもライブ一覧に出ない場合がある。トレースは Ryzen から ROCK の OTLP Collector へ送信し、Tempo のローカルストレージに7日間保存する。送信に失敗した場合は CI ログに `nix-ci-trace` の警告を出し、元のコマンドの終了結果を維持する。

両ホストへの設定適用後、Forgejo で手動実行し、実行中の一覧に run が現れることと、終了後に同じ run のトレースが開けることを確認する。

`nix-ci-trace` は `--log-format internal-json` の activity 種別（copy・transfer・build・substitution）を読む。種別の番号は Lix と Determinate Nix で共通。Determinate Nix 独自の種別は無視する。Determinate Nix 自体の OpenTelemetry 出力は、`OTEL_EXPORTER_OTLP_ENDPOINT` か `otlp-endpoint` を設定しない限り無効で、CI のトレースと二重に送信されない。

`nix-exporter` は `nix.package` の Nix、`nixbld` グループ、`nix-daemon.service` の cgroup を使ってビルドを検出する。Nix の実装を切り替えた後は、Ryzen でビルドを実行しながら次の値が増えることと、`nix_exporter_collection_success` が `1` のままであることを確認する。

```console
curl -fsS http://127.0.0.1:9110/metrics | grep -E '^nix_exporter_(active_builds|collection_success) '
```
