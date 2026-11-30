{
  description = "Text Editor: tree-sitter runtime and grammars, and Neovim";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "aarch64-darwin";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;
      g = pkgs.tree-sitter-grammars;

      # nixpkgs only ships tree-sitter as a dylib with a /nix/store install
      # name. Build the runtime as a static library so the app doesn't depend
      # on the store at run time. lib.c includes every other source file.
      treeSitterStatic = pkgs.stdenv.mkDerivation {
        pname = "tree-sitter-static";
        inherit (pkgs.tree-sitter) version src;
        dontConfigure = true;
        buildPhase = ''
          $CC -O2 -std=c11 -fPIC -Ilib/include -Ilib/src -c lib/src/lib.c -o lib.o
          $AR rcs libtree-sitter.a lib.o
        '';
        installPhase = ''
          mkdir -p $out/lib $out/include
          cp libtree-sitter.a $out/lib/
          cp -r lib/include/tree_sitter $out/include/
        '';
      };

      # Grammar name (the suffix of its tree_sitter_<name> symbol) to package.
      grammars = {
        markdown = g.tree-sitter-markdown;
        markdown_inline = g.tree-sitter-markdown-inline;
        swift = g.tree-sitter-swift;
        rust = g.tree-sitter-rust;
        typescript = g.tree-sitter-typescript;
        tsx = g.tree-sitter-tsx;
        javascript = g.tree-sitter-javascript;
        python = g.tree-sitter-python;
        go = g.tree-sitter-go;
        bash = g.tree-sitter-bash;
        json = g.tree-sitter-json;
        yaml = g.tree-sitter-yaml;
        toml = g.tree-sitter-toml;
        html = g.tree-sitter-html;
        css = g.tree-sitter-css;
        sql = g.tree-sitter-sql;
      };

      js = "${g.tree-sitter-javascript}/queries";
      ts = "${g.tree-sitter-typescript.src}/queries";

      # Highlight queries, one file per grammar. TypeScript's queries only add
      # to JavaScript's, and nixpkgs leaves them out, so take them from source.
      queries = {
        javascript = [ "${js}/highlights.scm" "${js}/highlights-jsx.scm" ];
        typescript = [ "${js}/highlights.scm" "${ts}/highlights.scm" ];
        tsx = [ "${js}/highlights.scm" "${js}/highlights-jsx.scm" "${ts}/highlights.scm" ];
      }
      // lib.genAttrs [ "swift" "rust" "python" "go" "bash" "json" "yaml" "toml" "html" "css" "sql" ] (
        name: [ "${grammars.${name}}/queries/highlights.scm" ]
      );

      # Neovim runs the vim bindings. The official release links only system
      # libraries, so the app bundle can carry it. Its tree-sitter parsers
      # aren't needed.
      neovim = pkgs.fetchzip {
        url = "https://github.com/neovim/neovim/releases/download/v0.12.6/nvim-macos-arm64.tar.gz";
        hash = "sha256-Dh42iSiWFshJYMX8l0/d8aLVYEraXXIB5IF1Rq4Uaog=";
      };

      deps = pkgs.runCommand "text-editor-deps" { } ''
        mkdir -p $out/grammars $out/queries $out/nvim/bin $out/nvim/share/nvim
        cp ${neovim}/bin/nvim $out/nvim/bin/
        cp -r ${neovim}/share/nvim/runtime $out/nvim/share/nvim/
        cp -r ${treeSitterStatic}/lib ${treeSitterStatic}/include $out/
        ${lib.concatStrings (
          lib.mapAttrsToList (name: drv: ''
            cp ${drv}/parser $out/grammars/${name}.dylib
          '') grammars
        )}
        ${lib.concatStrings (
          lib.mapAttrsToList (name: files: ''
            cat ${lib.escapeShellArgs files} > $out/queries/${name}.scm
          '') queries
        )}
      '';
    in
    {
      packages.${system}.default = deps;
      devShells.${system}.default = pkgs.mkShellNoCC {
        packages = [
          pkgs.just
          pkgs.tree-sitter
        ];
      };
    };
}
