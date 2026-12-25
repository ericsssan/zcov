{
  lib,
  stdenv,
  zig_0_17,
}:

stdenv.mkDerivation {
  pname = "zig-cov";
  version = builtins.head (
    builtins.match ''.*\.version = "([^"]+)".*'' (builtins.readFile ./build.zig.zon)
  );

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./build.zig
      ./build.zig.zon
      ./src
    ];
  };

  # Zig's setup hook builds and installs: bin/zig-cov and lib/zig-cov-rt.o.
  nativeBuildInputs = [ zig_0_17 ];

  # zig-cov runs the `zig` on PATH, the one the measured project is built with,
  # so none is wrapped in here.

  meta = {
    description = "Code coverage for Zig";
    homepage = "https://github.com/ericsssan/zcov";
    license = lib.licenses.mit;
    mainProgram = "zig-cov";
    platforms = lib.platforms.linux;
  };
}
