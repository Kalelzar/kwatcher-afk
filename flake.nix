{
  description = "kwatcher AFK watcher";

  inputs = {
    # The framework, at the same commit as the submodule vendor/kwatcher, which
    # is for plain `zig build` (nix/README.md there).
    kwatcher.url = "git+ssh://git@git.kalelzar.xyz/kalelzar/kwatcher.git?exportIgnore=1&ref=v2";
  };

  outputs = { self, kwatcher }: kwatcher.lib.mkKwApp {
    inherit self;
    name = "kwatcher-afk";
    description = "kwatcher AFK watcher";
    buildFlags = [ "-Dexe" ];
    withUiFlags = [ "-Dexe" "-Dui=true" ];
    optionalBuildFlags = [ ];
    windows = true;
    # It has always been published for glibc.
    linuxAbi = "gnu";
  };
}
