# ROCK 3B のノード監視

ROCK 3B の Prometheus が `rock3b` と `ryzen` の Node Exporter を30秒間隔で収集する。時系列は ROCK の NVMe に保存し、保持期間は15日、TSDB の保持サイズの上限は2 GBとする。

ROCK 上の Exporter はループバック経由で収集する。Ryzen の `192.168.11.201:9100` は、LAN 側の `enp39s0` で ROCK の `192.168.11.101` からの接続を許可する。この2台の LAN アドレスを変更するときは、両ホストの監視設定を更新する。

## Grafana を開く

既存の Cloudflare Tunnel `rock3b-homelab` が `telem.floating-gate.com` を ROCK の `http://127.0.0.1:3001` に転送する。DNS レコードを作成し直す場合は、Cloudflare の管理用証明書がある端末で次を実行する。

```console
cloudflared tunnel route dns rock3b-homelab telem.floating-gate.com
```

両ホストに設定を適用した後、ブラウザーで [Grafana](https://telem.floating-gate.com/) を開き、`admin` でログインする。初期パスワードを取り出すには、SOPS の復号鍵がある Wayland セッションで次を実行する。

```console
nix develop -c sops decrypt --extract '["grafana_admin_password"]' secrets/rock3b-grafana.yaml | wl-copy --trim-newline
```

Grafana は初回起動時にこのパスワードで管理者を作成する。作成後のパスワード変更は Grafana 側で行う。ROCK での復号には管理用 SSH の Ed25519 ホスト鍵を使用する。OS の再インストールなどでこの鍵を変更する場合は、`.sops.yaml` の ROCK 用の受信者を更新し、管理用の SOPS 鍵で `sops updatekeys secrets/rock3b-grafana.yaml` を実行する。

## 収集を確認する

Grafana で **Node overview** を開き、`rock3b` と `ryzen` が両方 **Up** になることを確認する。詳細は Explore で `up{job="node"}` を実行する。

ROCK で Prometheus の API から収集状況も確認できる。

```console
curl -fsS http://127.0.0.1:9090/api/v1/targets
```
