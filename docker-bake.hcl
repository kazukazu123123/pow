# docker buildx bake の定義。compose.yaml のサービス名と target 名を揃えてあるので、
# -f 無しで `docker buildx bake` しても compose とマージされ、image: がそのままローカルのタグになる。
#
# タグはここで固定しない。CI ではメタデータ（docker/metadata-action）の出力を後から読ませて差し替えるが、
# 同じ target に tags を書くとそちらが優先されてしまうため、タグの出どころは compose かメタデータのどちらか一方にする。

group "default" {
  targets = ["discordbot-pow", "migrate"]
}

# CI ではローカルのタグとラベルをメタデータ（docker/metadata-action）の出力で差し替える。
# --file で後から読ませた定義ほど優先されるので、継承元を空のまま置いておく。
target "docker-metadata-action" {}
target "docker-metadata-action-migrate" {}

target "discordbot-pow" {
  inherits   = ["docker-metadata-action"]
  context    = "."
  dockerfile = "Dockerfile"
  target     = "runner"
}

target "migrate" {
  inherits   = ["docker-metadata-action-migrate"]
  context    = "."
  dockerfile = "Dockerfile"
  target     = "migrate"
}
