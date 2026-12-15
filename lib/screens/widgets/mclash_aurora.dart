import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Mclash's "Aurora" visual language.
///
/// Own-brand take on the YIVPN-style minimal client: a light, airy backdrop,
/// floating power orb, soft cards and a focus on the connection state. The
/// brand colour comes from Mclash's navy logo instead of YIVPN's green.
///
/// This file is intentionally self-contained so the new home, node picker and
/// bottom navigation can share one consistent set of tokens without touching
/// the rest of the app's theme.
class MclashAuroraPalette {
  const MclashAuroraPalette({
    required this.dark,
    required this.backgroundTop,
    required this.backgroundBottom,
    required this.surface,
    required this.surfaceSoft,
    required this.ink,
    required this.inkSoft,
    required this.inkMuted,
    required this.accent,
    required this.accentDeep,
    required this.accentTint,
    required this.success,
    required this.onAccent,
    required this.hairline,
    required this.shadow,
    required this.glow,
    required this.orbIdleTop,
    required this.orbIdleBottom,
    required this.orbConnectedTop,
    required this.orbConnectedBottom,
  });

  final bool dark;
  final Color backgroundTop;
  final Color backgroundBottom;
  final Color surface;
  final Color surfaceSoft;
  final Color ink;
  final Color inkSoft;
  final Color inkMuted;
  final Color accent;
  final Color accentDeep;
  final Color accentTint;
  final Color success;
  final Color onAccent;
  final Color hairline;
  final Color shadow;
  final Color glow;
  final Color orbIdleTop;
  final Color orbIdleBottom;
  final Color orbConnectedTop;
  final Color orbConnectedBottom;

  static MclashAuroraPalette of(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark ? _dark : _light;
  }

  static const MclashAuroraPalette _light = MclashAuroraPalette(
    dark: false,
    backgroundTop: Color(0xFFF8FAFE),
    backgroundBottom: Color(0xFFEDF2FA),
    surface: Color(0xFFFFFFFF),
    surfaceSoft: Color(0xFFF2F6FC),
    ink: Color(0xFF0B1B33),
    inkSoft: Color(0xFF4F5F78),
    inkMuted: Color(0xFF8C99AD),
    accent: Color(0xFF1C4B97),
    accentDeep: Color(0xFF12356F),
    accentTint: Color(0xFFE7EEFA),
    success: Color(0xFF17A673),
    onAccent: Color(0xFFFFFFFF),
    hairline: Color(0xFFE3EAF5),
    shadow: Color(0xFF16325C),
    glow: Color(0xFF5B8DEF),
    orbIdleTop: Color(0xFFFFFFFF),
    orbIdleBottom: Color(0xFFE5ECF7),
    orbConnectedTop: Color(0xFF2F62BD),
    orbConnectedBottom: Color(0xFF15356F),
  );

  static const MclashAuroraPalette _dark = MclashAuroraPalette(
    dark: true,
    backgroundTop: Color(0xFF0B1020),
    backgroundBottom: Color(0xFF111A2C),
    surface: Color(0xFF151F33),
    surfaceSoft: Color(0xFF1C2A42),
    ink: Color(0xFFEEF4FF),
    inkSoft: Color(0xFFAFBED8),
    inkMuted: Color(0xFF7E8FAC),
    accent: Color(0xFF7FB2FF),
    accentDeep: Color(0xFFB8D4FF),
    accentTint: Color(0xFF1E3152),
    success: Color(0xFF45D6A1),
    onAccent: Color(0xFFFFFFFF),
    hairline: Color(0xFF26354F),
    shadow: Color(0xFF000000),
    glow: Color(0xFF5C8FFF),
    orbIdleTop: Color(0xFF21304B),
    orbIdleBottom: Color(0xFF141E31),
    orbConnectedTop: Color(0xFF4E8BFF),
    orbConnectedBottom: Color(0xFF2450A4),
  );
}

/// Full-screen backdrop used by the connection page.
///
/// The glows are static (no repaint animation) so the idle home page does not
/// burn frames — the app has a history of idle-animation CPU regressions.
class MclashAuroraBackdrop extends StatelessWidget {
  const MclashAuroraBackdrop({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final p = MclashAuroraPalette.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [p.backgroundTop, p.backgroundBottom],
            ),
          ),
        ),
        Positioned(
          top: -150,
          right: -120,
          child: _AuroraGlow(
            color: p.glow,
            size: 380,
            opacity: p.dark ? 0.18 : 0.16,
          ),
        ),
        Positioned(
          top: 240,
          left: -180,
          child: _AuroraGlow(
            color: p.accent,
            size: 400,
            opacity: p.dark ? 0.12 : 0.06,
          ),
        ),
        child,
      ],
    );
  }
}

class _AuroraGlow extends StatelessWidget {
  const _AuroraGlow({
    required this.color,
    required this.size,
    required this.opacity,
  });

  final Color color;
  final double size;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(
            colors: [
              color.withValues(alpha: opacity),
              color.withValues(alpha: 0),
            ],
          ),
        ),
      ),
    );
  }
}

/// Rounded glass-like card used across the new home and node picker.
class MclashAuroraCard extends StatelessWidget {
  const MclashAuroraCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.margin,
    this.radius = 26,
    this.color,
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final double radius;
  final Color? color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = MclashAuroraPalette.of(context);
    final shape = BorderRadius.circular(radius);
    return Padding(
      padding: margin ?? EdgeInsets.zero,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color ?? p.surface,
          borderRadius: shape,
          boxShadow: [
            BoxShadow(
              color: p.shadow.withValues(alpha: p.dark ? 0.34 : 0.08),
              blurRadius: 26,
              offset: const Offset(0, 12),
              spreadRadius: -8,
            ),
          ],
        ),
        child: Material(
          color: color ?? p.surface,
          borderRadius: shape,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            borderRadius: shape,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: shape,
                border: Border.all(color: p.hairline),
              ),
              padding: padding,
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// The large one-tap power control.
///
/// It intentionally uses only [AnimatedContainer] transitions (no repeating
/// controller) so the orb can be the visual centrepiece without keeping the
/// UI at 60 fps while idle.
class MclashAuroraOrb extends StatefulWidget {
  const MclashAuroraOrb({
    super.key,
    required this.connected,
    required this.busy,
    required this.enabled,
    required this.onTap,
    this.tapKey,
    this.semanticLabel,
  });

  final bool connected;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;
  final Key? tapKey;
  final String? semanticLabel;

  @override
  State<MclashAuroraOrb> createState() => _MclashAuroraOrbState();
}

class _MclashAuroraOrbState extends State<MclashAuroraOrb> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final connected = widget.connected;
    final busy = widget.busy;
    final enabled = widget.enabled;
    final onTap = widget.onTap;
    final p = MclashAuroraPalette.of(context);
    final glowColor = connected ? p.accent : p.glow;
    final orb = SizedBox(
      width: 196,
      height: 196,
      child: Stack(
        alignment: Alignment.center,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
            width: 184,
            height: 184,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: glowColor.withValues(alpha: p.dark ? 0.10 : 0.08),
              boxShadow: [
                BoxShadow(
                  color: glowColor.withValues(alpha: p.dark ? 0.34 : 0.30),
                  blurRadius: connected ? 40 : 30,
                  spreadRadius: connected ? 6 : 2,
                ),
                BoxShadow(
                  color: p.shadow.withValues(alpha: p.dark ? 0.55 : 0.16),
                  blurRadius: 28,
                  offset: const Offset(0, 16),
                ),
              ],
            ),
          ),
          AnimatedContainer(
            duration: const Duration(milliseconds: 280),
            width: 160,
            height: 160,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: _focused
                    ? p.accent.withValues(alpha: 0.85)
                    : (p.dark ? Colors.white : glowColor).withValues(
                        alpha: p.dark ? 0.07 : 0.10,
                      ),
                width: _focused ? 2 : 1.2,
              ),
            ),
          ),
          AnimatedContainer(
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
            width: 124,
            height: 124,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                center: const Alignment(-0.34, -0.42),
                radius: 1.05,
                colors: connected
                    ? [p.orbConnectedTop, p.orbConnectedBottom]
                    : [p.orbIdleTop, p.orbIdleBottom],
              ),
              border: Border.all(
                color: Colors.white.withValues(
                  alpha: connected ? 0.34 : (p.dark ? 0.10 : 0.9),
                ),
                width: 1.2,
              ),
              boxShadow: [
                BoxShadow(
                  color: (connected ? p.accentDeep : Colors.white).withValues(
                    alpha: connected ? 0.30 : 0.45,
                  ),
                  blurRadius: 14,
                  offset: const Offset(0, 8),
                  spreadRadius: -4,
                ),
              ],
            ),
            child: Center(
              child: busy
                  ? SizedBox(
                      width: 34,
                      height: 34,
                      child: CircularProgressIndicator(
                        strokeWidth: 3,
                        color: connected ? Colors.white : p.accent,
                      ),
                    )
                  : Icon(
                      Icons.power_settings_new_rounded,
                      size: 50,
                      color: connected ? p.onAccent : p.accent,
                    ),
            ),
          ),
        ],
      ),
    );

    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: widget.semanticLabel,
        onTap: enabled ? onTap : null,
        child: FocusableActionDetector(
          enabled: enabled,
          mouseCursor: enabled
              ? SystemMouseCursors.click
              : SystemMouseCursors.basic,
          onShowFocusHighlight: (value) {
            if (mounted && value != _focused) {
              setState(() => _focused = value);
            }
          },
          shortcuts: const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
            SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          },
          actions: <Type, Action<Intent>>{
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                if (enabled) {
                  onTap();
                }
                return null;
              },
            ),
          },
          child: GestureDetector(
            key: widget.tapKey,
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? onTap : null,
            child: orb,
          ),
        ),
      ),
    );
  }
}

class MclashAuroraModeOption {
  const MclashAuroraModeOption({required this.value, required this.label});

  final int value;
  final String label;
}

/// Pill-shaped segmented control for the routing mode (规则 / 全局 / TUN).
class MclashAuroraModeSelector extends StatelessWidget {
  const MclashAuroraModeSelector({
    super.key,
    required this.options,
    required this.selectedValue,
    required this.onChanged,
    this.enabled = true,
  });

  final List<MclashAuroraModeOption> options;
  final int selectedValue;
  final ValueChanged<int> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final p = MclashAuroraPalette.of(context);
    return Container(
      height: 40,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: p.surfaceSoft,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: p.hairline),
      ),
      child: Row(
        children: [
          for (final option in options)
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: _ModeItem(
                  key: ValueKey('aurora-mode-${option.value}'),
                  option: option,
                  selected: option.value == selectedValue,
                  enabled: enabled,
                  onTap: () => onChanged(option.value),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ModeItem extends StatelessWidget {
  const _ModeItem({
    super.key,
    required this.option,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final MclashAuroraModeOption option;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = MclashAuroraPalette.of(context);
    final selectedFg = p.dark ? const Color(0xFF07162D) : Colors.white;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: enabled ? onTap : null,
          borderRadius: BorderRadius.circular(14),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? p.accent : Colors.transparent,
              borderRadius: BorderRadius.circular(14),
              boxShadow: selected
                  ? [
                      BoxShadow(
                        color: p.accent.withValues(alpha: p.dark ? 0.28 : 0.32),
                        blurRadius: 12,
                        offset: const Offset(0, 4),
                      ),
                    ]
                  : null,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (selected) ...[
                  Icon(Icons.check_rounded, size: 13, color: selectedFg),
                  const SizedBox(width: 4),
                ],
                Text(
                  option.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? selectedFg : p.inkSoft,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Small round icon button used by the node picker header and the node pill.
class MclashAuroraIconButton extends StatelessWidget {
  const MclashAuroraIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    this.onTap,
    this.loading = false,
    this.size = 38,
    this.filled = true,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;
  final bool loading;
  final double size;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final p = MclashAuroraPalette.of(context);
    final enabled = onTap != null && !loading;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: tooltip,
        child: Material(
          color: filled ? p.surfaceSoft : Colors.transparent,
          shape: CircleBorder(
            side: filled ? BorderSide(color: p.hairline) : BorderSide.none,
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: enabled ? onTap : null,
            child: SizedBox(
              width: size,
              height: size,
              child: Center(
                child: loading
                    ? SizedBox(
                        width: size * 0.42,
                        height: size * 0.42,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: p.accent,
                        ),
                      )
                    : Icon(
                        icon,
                        size: size * 0.48,
                        color: enabled ? p.inkSoft : p.inkMuted,
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
