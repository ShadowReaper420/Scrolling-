{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.wayland.windowManager.hyprland.scrollingpp;
  inherit (lib) mkOption mkEnableOption types;

  lua = lib.generators.mkLuaInline;
  bind = key: action: { _args = [ key (lua action) ]; };
  repeating = key: action: { _args = [ key (lua action) { repeating = true; } ]; };

  layoutCfg = { frames = cfg.frames.enable; } // cfg.settings;
  tag = name: default: layoutCfg.${name} or default;

  mod = cfg.binds.modifier;
  layoutBinds = [
    (bind "${mod} + M" ''hl.dsp.layout("colresize 1.0")'')
    (bind "${mod} + V" ''hl.dsp.layout("colresize +conf")'')
    (bind "${mod} + left" ''hl.dsp.layout("focus l")'')
    (bind "${mod} + right" ''hl.dsp.layout("focus r")'')
    (bind "${mod} + up" ''hl.dsp.layout("focus u")'')
    (bind "${mod} + down" ''hl.dsp.layout("focus d")'')
    (bind "${mod} + period" ''hl.dsp.layout("movewin r")'')
    (bind "${mod} + comma" ''hl.dsp.layout("expel")'')
    (bind "${mod} + C" ''hl.dsp.layout("lock")'')
    (bind "${mod} + SHIFT + C" ''hl.dsp.layout("inner next")'')
    (bind "${mod} + ALT + D" ''hl.dsp.layout("inner dwindle")'')
    (bind "${mod} + ALT + C" ''hl.dsp.layout("inner center")'')
    (bind "${mod} + ALT + M" ''hl.dsp.layout("inner master")'')
    (bind "${mod} + SHIFT + RETURN" ''hl.dsp.layout("master")'')
    (bind "${mod} + CTRL + left" ''hl.dsp.layout("movewin l")'')
    (bind "${mod} + CTRL + right" ''hl.dsp.layout("movewin r")'')
    (bind "${mod} + ALT + left" ''hl.dsp.layout("focuscol l")'')
    (bind "${mod} + ALT + right" ''hl.dsp.layout("focuscol r")'')
    (bind "${mod} + SHIFT + left" ''hl.dsp.layout("move l")'')
    (bind "${mod} + SHIFT + right" ''hl.dsp.layout("move r")'')
    (bind "${mod} + SHIFT + up" ''hl.dsp.layout("move u")'')
    (bind "${mod} + SHIFT + down" ''hl.dsp.layout("move d")'')
    (repeating "${mod} + CTRL + ALT + left" ''hl.dsp.layout("resize -0.05 0")'')
    (repeating "${mod} + CTRL + ALT + right" ''hl.dsp.layout("resize 0.05 0")'')
    (repeating "${mod} + CTRL + ALT + up" ''hl.dsp.layout("resize 0 -0.05")'')
    (repeating "${mod} + CTRL + ALT + down" ''hl.dsp.layout("resize 0 0.05")'')
  ];
in
{
  options.wayland.windowManager.hyprland.scrollingpp = {
    enable = mkEnableOption "the scrolling++ columns layout for Hyprland (Lua config only)";

    setLayout = mkOption {
      type = types.bool;
      default = true;
      description = ''Set `general.layout` to `"lua:columns"`.'';
    };

    settings = mkOption {
      type = types.attrsOf types.anything;
      default = { };
      example = lib.literalExpression ''
        {
          col_width = 0.6;
          presets = [ 0.5 0.75 1.0 ];
          default_inner = "center";
          close_hold = 400;
        }
      '';
      description = ''
        Overrides for the `cfg` table at the top of columns.lua, written as a
        global `COLUMNS_CFG` table that the layout reads when it loads.
      '';
    };

    rules = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Add the window and layer rules the layout relies on: a border colour
          for the focused column, thinner borders in framed columns, no
          focus-follows-mouse for windows behind the center window, and no
          animation for the frame overlay.
        '';
      };

      focusBorderColor = mkOption {
        type = types.nullOr types.anything;
        default = "rgba(89b4faee)";
        example = lib.literalExpression ''
          lib.generators.mkLuaInline '''{ colors = { "rgba(89b4faee)", "rgba(94e2d5ee)" }, angle = 45 }'''
        '';
        description = ''
          Border colour of the unfocused windows in the focused column: a
          colour string, or a gradient as Lua. `null` adds no rule.
        '';
      };

      framedBorderSize = mkOption {
        type = types.nullOr types.int;
        default = 2;
        description = "Border size of windows in a framed column. `null` adds no rule.";
      };
    };

    frames = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Draw a frame around every column with more than one window (and the
          locked column), using the hypr-column-frames overlay.
        '';
      };

      package = mkOption {
        type = types.package;
        default = pkgs.callPackage ./package.nix { };
        defaultText = lib.literalExpression "pkgs.callPackage ./package.nix { }";
        description = "The hypr-column-frames package.";
      };

      width = mkOption {
        type = types.number;
        default = 2;
        description = "Frame line width, px.";
      };

      radius = mkOption {
        type = types.number;
        default = 12;
        description = "Frame corner radius, px.";
      };

      colors = mkOption {
        type = types.submodule {
          options = {
            normal = mkOption {
              type = types.str;
              default = "ffffff40";
            };
            focus = mkOption {
              type = types.str;
              default = "89b4faff";
            };
            locked = mkOption {
              type = types.str;
              default = "f38ba8ff";
            };
          };
        };
        default = { };
        description = "Frame colours as RRGGBBAA hex, without `#`.";
      };

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Extra arguments for hypr-column-frames.";
      };
    };

    binds = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Add a default set of keybinds for the layout's messages.";
      };

      modifier = mkOption {
        type = types.str;
        default = "SUPER";
        description = "Modifier for the default keybinds.";
      };
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = config.wayland.windowManager.hyprland.configType == "lua";
            message = "scrolling++ needs wayland.windowManager.hyprland.configType = \"lua\".";
          }
        ];

        wayland.windowManager.hyprland.extraLuaFiles = {
          "04-columns-cfg" = "COLUMNS_CFG = ${lib.generators.toLua { } layoutCfg}\n";
          "05-columns" = builtins.readFile ../columns.lua;
        };
      }

      (lib.mkIf cfg.setLayout {
        wayland.windowManager.hyprland.settings.config.general.layout = "lua:columns";
      })

      (lib.mkIf cfg.rules.enable {
        wayland.windowManager.hyprland.settings = {
          window_rule =
            lib.optional (cfg.rules.focusBorderColor != null) {
              name = "column-focused";
              match = {
                tag = tag "tag_focus" "col_focus";
                focus = false;
              };
              border_color = cfg.rules.focusBorderColor;
            }
            ++ lib.optional (cfg.frames.enable && cfg.rules.framedBorderSize != null) {
              name = "column-framed";
              match.tag = tag "tag_framed" "col_framed";
              border_size = cfg.rules.framedBorderSize;
            }
            ++ [
              {
                name = "column-center-background";
                match.tag = tag "tag_bg" "col_bg";
                no_follow_mouse = true;
              }
            ];

          layer_rule = lib.optional cfg.frames.enable {
            name = "column-frames";
            match.namespace = "^hypr-column-frames$";
            no_anim = true;
            # above other bottom-layer surfaces, e.g. linux-wallpaperengine
            order = -1;
          };
        };
      })

      (lib.mkIf cfg.binds.enable {
        wayland.windowManager.hyprland.settings.bind = layoutBinds;
      })

      (lib.mkIf cfg.frames.enable {
        systemd.user.services.hypr-column-frames = {
          Unit = {
            Description = "Frames around scrolling++ layout columns";
            PartOf = [ "hyprland-session.target" ];
            After = [ "hyprland-session.target" ];
          };
          Service = {
            ExecStart = lib.escapeShellArgs (
              [
                (lib.getExe cfg.frames.package)
                "--width"
                (toString cfg.frames.width)
                "--radius"
                (toString cfg.frames.radius)
                "--color-normal"
                cfg.frames.colors.normal
                "--color-focus"
                cfg.frames.colors.focus
                "--color-locked"
                cfg.frames.colors.locked
              ]
              ++ lib.optionals (layoutCfg ? frame_file) [
                "--file"
                layoutCfg.frame_file
              ]
              ++ cfg.frames.extraArgs
            );
            Restart = "on-failure";
            RestartSec = 2;
          };
          Install.WantedBy = [ "hyprland-session.target" ];
        };
      })
    ]
  );
}
