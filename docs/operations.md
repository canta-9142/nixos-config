# 統合後の操作と移行

## 構成とビルド

正本は `jinji/nixos-config`、作業ディレクトリは各機の `~/nixos-config` とする。
旧 `servers-config` の checkout や稼働中サービスは、この変更だけでは削除・変更されない。

| ホスト | セレクター | 実行環境 | カーネルのビルド環境 |
|---|---|---|---|
| Inspiron 5425 | `inspiron5425` | x86_64-linux | x86_64-linux |
| Ryzen | `ryzen` | x86_64-linux | x86_64-linux |
| ROCK 3B | `rock3b` | aarch64-linux | x86_64-linux → aarch64-linux |
| Cubie A5E | `cubiea5e` | aarch64-linux | x86_64-linux → aarch64-linux |

```console
nix develop
nix fmt
statix check .
deadnix --fail .
nix flake check --no-build --all-systems
nix build .#nixosConfigurations.ryzen.config.system.build.toplevel
nix build .#rock3b-image --out-link result-rock3b-image
nix build .#cubiea5e-image --out-link result-cubiea5e-image
```

イメージは `rock3b-nvme.img`・`cubiea5e-nvme.img`。既存の U-Boot を利用する。
評価とビルドは実機への適用とは独立している。サービスの動作確認は各ホストの手順に従う。
カーネルビルドでは ccache を使用しない。
Inspiron の builder 登録も x86_64・aarch64 の両方を指定する。
ARM のユーザーランド生成には Ryzen の既存の binfmt エミュレーションを使う。

旧 ccache のデータは設定変更だけでは削除されない。旧構成のカーネルビルドが
動いていない状態で、設定反映前に容量を回収する場合は、Nix sandbox が参照する
空ディレクトリを残して中身を削除する。

```console
sudo find /srv/kernel/ccache -xdev -depth -mindepth 1 -delete
```

Ryzen に新設定を適用し、
旧構成のカーネルビルドが動いていないことを確認した後、Ryzen で削除する。

```console
sudo rm -rf -- /srv/kernel/ccache
```

## Nix の実装

全4台で [Determinate Nix](https://docs.determinate.systems/) を使う。`modules/system/nix/default.nix` が
FlakeHub の `DeterminateSystems/determinate` の NixOS モジュールを読み込み、`nix.package` と
`nix-daemon.service` を Determinate Nix と `determinate-nixd` に置き換える。
`config.nix.package` を参照する builder、CI、キャッシュ公開・ミラー同期、`nsr` / `nbr` も同じ Nix を使う。

`/etc/nix/nix.conf` は `determinate-nixd` が管理する。NixOS の `nix.settings` は
`/etc/nix/nix.custom.conf` に書き出され、`nix.conf` から読み込まれる。
設定は引き続き `nix.settings` で行い、`/etc/nix/nix.conf` を直接編集しない。
flake は既定で有効だが、明示のため `extra-experimental-features` に `nix-command` と `flakes` を残している。

Determinate Nix のビルド済みバイナリは `https://install.determinate.systems` から取得する。
各ホストの `nix.settings`（`modules/system/nix/default.nix`）に取得先と公開鍵を設定している。
`determinate` 入力には `follows` を付けない。付けると公式キャッシュと一致せず、
特に ARM 2台分を Ryzen の binfmt でソースビルドすることになる。

### Lix からの切り替え（初回のみ）

切り替え前の daemon は Determinate のキャッシュを信頼していない。
信頼していない場合もソースビルドで適用できるが、時間がかかる。
非 trusted の `nix-ci` が CI で同じビルドを行わないよう、Ryzen から順に適用する。

```console
nh os switch -- \
  --option extra-substituters https://install.determinate.systems \
  --option extra-trusted-public-keys cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM=
```

1. Ryzen に適用する。
2. Inspiron に適用する。
3. ROCK 3B と Cubie A5E を `ha-deploy` で適用する。カーネルと HA 定義は変わらないため、再起動を伴わない切り替えになる。

適用後は各ホストで `nix --version` が `Determinate Nix` を表示し、
`systemctl status nix-daemon` の実行コマンドが `determinate-nixd` であることを確認する。
Ryzen では [監視の手順](monitoring.md#nix-ci-のビルドを確認する) に従い、`nix-exporter` がビルドを数えることも確認する。

## CI とキャッシュ

`.forgejo/workflows/nix-cache.yml` の一つのワークフローで全ホストを扱う。
`nix build` の対象は `scripts/nix-cache-targets`。4台の system closure と、Ryzen・ROCK 3B・Cubie A5E の deploy-rs ステージングプロファイルを署名して公開する。
ノートPC向けの `devShells.x86_64-linux.default` は `nix print-dev-env --profile` で記録し、`nix develop` が使う環境とその依存関係を同じキャッシュに公開する。
rock3b と cubiea5e のディスクイメージは、初回セットアップや復旧時にこのページのビルドコマンドで生成する。
公開鍵は `modules/system/nix/cache.pub`。既存の laptop・server の鍵が同じことを確認して統合した。

- main への push は、カーネルの先行ビルド → 全対象ビルド → `nix flake check` → 署名公開 → 公開キャッシュの署名検証の順で実行する。
- JST 03:00 / 15:00 または手動の `update_lock` では、lock 更新 → カーネルの先行ビルド → 全対象ビルド → `nix flake check` → 署名公開・検証 → lock の push の順で実行する。
- main が進んだ場合は、新しい main を元に最大3回やり直す。未検証の lock は push しない。

カーネルは両方のジョブで `--max-jobs 1 --cores 15` で先にビルドする。続く全対象の `nix build`、`nix print-dev-env`、`nix flake check` は `--max-jobs 2 --cores 4` で実行し、実ビルド前に derivation 解決プロセスを終了させて評価ヒープを解放する。

runner は既存の `ryzen-nix-build` を継続利用する。登録ファイルと作業領域も維持する。
ワークフローは checkout 内の更新スクリプトを使うので、旧インストール済み updater に依存しない。
署名は既存の `nix-cache-publish` を経由し、秘密鍵を CI ユーザーへ渡さない。
公開グループは `nixos-config` に統一する。既存の `servers-config` グループの記録は書き換えず、
既存 GC の保持方針で管理する。

## 実機への移行（別途、利用者が行う作業）

1. 統合後の変更をレビューし、flake 評価とビルドを確認して正本へ push する。
2. 旧 `servers-config` 側の定期 CI を停止する。両方の lock 更新を並行運用しない。
3. 各サーバーに統合リポジトリを `~/nixos-config` として準備する。
4. Ryzen を適用する場合は `nix develop -c deploy .#ryzen` を使う。
   新設定ではサーバー専用 runner を廃し、Nix runner と Web runner を残す。
   旧 runner の状態ディレクトリや token はこのリポジトリから削除しない。
5. ARM 機は個別の起動・ディスク手順に従って適用する。
   適用後の `NH_OS_FLAKE` と `/etc/nixos` は統合 checkout を参照する。
6. Inspiron の適用後は OS ホスト名も `inspiron5425` になる。
   `nsr` / `nbr` は新しいセレクターと専用のリモート作業ディレクトリを使う。
   ログインし直して、新しい `NH_OS_FLAKE` をセッションへ反映する。

SSH 接続制限、sudo の認証方針、ディスク UUID、GC の保持期間は統合前の方針を引き継ぐ。
古い `docs/` の移行記録に旧リポジトリ名・旧 runner 名が出る場合、現在の操作は本ページを優先する。
