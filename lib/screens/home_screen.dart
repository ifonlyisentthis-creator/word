import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'package:intl/intl.dart';

import 'package:provider/provider.dart';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/app_theme.dart';

import '../models/profile.dart';
import '../models/vault_entry.dart' show deliveryCountdown;

import '../services/account_service.dart';

import '../services/auth_controller.dart';

import '../services/device_secret_service.dart';

import '../services/home_controller.dart';

import '../services/profile_service.dart';

import '../services/revenuecat_controller.dart';

import '../services/theme_provider.dart';

import '../services/vault_controller.dart';

import '../widgets/ambient_background.dart';

import '../widgets/premium_page_route.dart';

import '../widgets/soul_fire_button.dart';

import 'app_drawer.dart';

import 'my_vault_page.dart';

import 'vault_section.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final authController = context.watch<AuthController>();

    final user = authController.user;

    if (user == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final rc = context.read<RevenueCatController>();
    final tp = context.read<ThemeProvider>();
    // Use RevenueCat if ready, otherwise fall back to locally cached
    // subscription status (loaded from secure storage during splash).
    // This prevents a flash of free-tier UI while RevenueCat initializes.
    final subStatus = rc.isConfigured
        ? (rc.isLifetime ? 'lifetime' : rc.isPro ? 'pro' : 'free')
        : tp.subscriptionStatus;

    return ChangeNotifierProvider(
      key: ValueKey(user.id),

      create: (ctx) => HomeController(
        profileService: ProfileService(Supabase.instance.client),

        accountService: AccountService(
          client: Supabase.instance.client,

          deviceSecretService: DeviceSecretService(),
        ),

        themeProvider: ctx.read<ThemeProvider>(),
      )..initialize(user, subscriptionStatus: subStatus),

      child: _HomeView(userId: user.id),
    );
  }
}

class _GracePeriodCard extends StatefulWidget {
  const _GracePeriodCard({
    required this.executedAt,
    required this.graceEndDate,
    required this.graceExpired,
    required this.dateFormat,
  });

  final DateTime? executedAt;
  final DateTime? graceEndDate;
  final bool graceExpired;
  final DateFormat dateFormat;

  @override
  State<_GracePeriodCard> createState() => _GracePeriodCardState();
}

class _GracePeriodCardState extends State<_GracePeriodCard> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final errorColor = theme.colorScheme.error;
    final onSurface = theme.colorScheme.onSurface;

    final executedLabel = widget.executedAt != null
        ? widget.dateFormat.format(widget.executedAt!.toLocal())
        : 'recently';

    Duration remaining = Duration.zero;
    if (widget.graceEndDate != null) {
      final r = widget.graceEndDate!.difference(DateTime.now());
      if (!r.isNegative) remaining = r;
    }

    final days = remaining.inDays;
    final hours = remaining.inHours.remainder(24);
    final minutes = remaining.inMinutes.remainder(60);

    final countdownText = remaining == Duration.zero
        ? 'Cleanup in progress\u2026'
        : days > 0
        ? '${days}d ${hours}h remaining'
        : hours > 0
        ? '${hours}h ${minutes}m remaining'
        : minutes > 0 ? '${minutes}m remaining' : '<1m remaining';

    // Progress: 0 = just executed, 1 = grace fully elapsed
    double progressValue = 1.0;
    if (widget.graceEndDate != null && widget.executedAt != null) {
      final totalSec = widget.graceEndDate!
          .difference(widget.executedAt!)
          .inSeconds;
      if (totalSec > 0) {
        progressValue = (1.0 - remaining.inSeconds / totalSec).clamp(0.0, 1.0);
      }
    }

    return _SurfaceCard(
      child: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [errorColor.withValues(alpha: 0.10), Colors.transparent],
          ),
          borderRadius: BorderRadius.circular(22),
        ),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Status badge
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: errorColor.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: errorColor.withValues(alpha: 0.4)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 14,
                      color: errorColor,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        'GRACE PERIOD',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: errorColor,
                          letterSpacing: 1.6,
                          fontWeight: FontWeight.w700,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),

              // Countdown
              Text(
                countdownText,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: errorColor,
                ),
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: progressValue,
                  minHeight: 6,
                  backgroundColor: onSurface.withValues(alpha: 0.08),
                  valueColor: AlwaysStoppedAnimation<Color>(errorColor),
                ),
              ),

              const SizedBox(height: 20),

              // Explanation
              Text(
                'Protocol executed on $executedLabel',
                style: theme.textTheme.titleSmall?.copyWith(color: onSurface),
              ),
              const SizedBox(height: 8),
              Text(
                'All vault entries have been delivered to your beneficiaries. '
                'Your sent data will be permanently erased after 30 days.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: onSurface.withValues(alpha: 0.60),
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 16),

              // Divider
              Divider(color: onSurface.withValues(alpha: 0.08), height: 1),
              const SizedBox(height: 16),

              // Blocked features notice
              Row(
                children: [
                  Icon(
                    Icons.lock_outline,
                    size: 16,
                    color: onSurface.withValues(alpha: 0.30),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'All features are disabled during the grace period. '
                      'Your account will automatically reset once cleanup completes.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: onSurface.withValues(alpha: 0.30),
                        fontSize: 11,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HomeView extends StatefulWidget {
  const _HomeView({required this.userId});

  final String userId;

  @override
  State<_HomeView> createState() => _HomeViewState();
}

class _HomeViewState extends State<_HomeView> with WidgetsBindingObserver {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  final ScrollController _scrollController = ScrollController();
  Timer? _boundaryCheck;
  DateTime? _lastBoundaryRefresh;

  Future<void> _refreshDeliveryState() async {
    if (!mounted || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    final hc = context.read<HomeController>();
    if (hc.isLoading || hc.isBanned) return;
    _lastBoundaryRefresh = DateTime.now();
    await Future.wait([hc.autoCheckIn(), hc.refreshVaultStatus()]);
  }

  final DateFormat _dateFormat = DateFormat('MMM d, yyyy');

  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addObserver(this);
    _boundaryCheck = Timer.periodic(const Duration(minutes: 1), (_) {
      if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      final hc = context.read<HomeController>();
      final now = DateTime.now();
      final wait = _lastBoundaryRefresh;
      if (wait != null && now.difference(wait) < const Duration(minutes: 5)) return;
      final due = hc.isScheduledMode
          ? hc.nextScheduledAt?.isAfter(now) == false
          : hc.hasVaultEntries && hc.profile?.isExpired == true;
      if (hc.graceExpired || hc.deliveryInProgress || due) {
        unawaited(_refreshDeliveryState());
      }
    });
  }

  @override
  void dispose() {
    _boundaryCheck?.cancel();
    WidgetsBinding.instance.removeObserver(this);

    _scrollController.dispose();

    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Delay so the lock screen appears first — prevents visible data refresh
      // behind the authentication gate.
      Future.delayed(const Duration(milliseconds: 800), () {
        if (mounted) unawaited(_refreshDeliveryState());
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<HomeController>();

    // ── Full-screen ban notice ──────────────────────────────────────────
    if (controller.isBanned) {
      return Scaffold(
        body: Stack(
          children: [
            const RepaintBoundary(child: AmbientBackground()),
            SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.block, size: 64, color: Colors.red.shade300),
                      const SizedBox(height: 24),
                      Text(
                        'Account Suspended',
                        style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'This account has been suspended.\nYou will be signed out shortly.',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: Colors.white70,
                        ),
                      ),
                      const SizedBox(height: 32),
                      const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white38),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    final revenueCat = context.watch<RevenueCatController>();

    final profile = controller.profile;

    // Theme sync is now handled in HomeController.initialize() — not here.
    // Syncing in build() was overriding user selections with stale data.

    final isInGracePeriod = controller.isInGracePeriod;

    // Use RevenueCat if ready, otherwise fall back to cached sub status
    // to avoid a flash of free-tier UI while RevenueCat initializes.
    final cachedSub = context.watch<ThemeProvider>().subscriptionStatus;
    final isLifetime = revenueCat.isConfigured
        ? revenueCat.isLifetime
        : cachedSub == 'lifetime';

    final isPro = revenueCat.isConfigured
        ? (revenueCat.isPro || revenueCat.isLifetime)
        : (cachedSub == 'pro' || cachedSub == 'lifetime');

    return Scaffold(
      key: _scaffoldKey,
      resizeToAvoidBottomInset: false,

      drawer: AppDrawer(userId: widget.userId),

      body: Stack(
        children: [
          const RepaintBoundary(child: AmbientBackground()),

          SafeArea(
            child: RefreshIndicator(
              displacement: 50,
              edgeOffset: 10,
              strokeWidth: 2,
              onRefresh: () async {
                final hc = context.read<HomeController>();
                await Future.wait([hc.autoCheckIn(), hc.refreshVaultStatus()]);
              },
              color: Theme.of(context).colorScheme.primary,
              backgroundColor: context
                  .select<ThemeProvider, Color>(
                    (tp) => tp.themeData.cardGradientStart,
                  ),
              child: ListView(
                controller: _scrollController,

                physics: const AlwaysScrollableScrollPhysics(),

                scrollCacheExtent: ScrollCacheExtent.pixels(500),

                padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),

                children: [
                  _HeaderRow(
                    isPro: isPro,

                    isLifetime: isLifetime,

                    onMenu: () => _scaffoldKey.currentState?.openDrawer(),
                  ),

                  const SizedBox(height: 16),

                  // Timer OR Grace period card (grace replaces timer)
                  // In scheduled mode, show Time Capsule card instead of timer
                  // Use cached mode (via controller.isScheduledMode fallback) even
                  // when profile is still loading so the correct card shape renders
                  // immediately — no skeleton → real card layout shift.
                  if (controller.isScheduledMode) ...[
                    const SizedBox(height: 16),
                    if (profile == null)
                      const _SkeletonCard()
                    else
                      RepaintBoundary(child: _TimeCapsuleCard(theme: context.watch<ThemeProvider>().themeData, controller: controller, isPro: isPro, isLifetime: isLifetime)),
                    const SizedBox(height: 16),
                    RepaintBoundary(child: _TimeCapsuleHowItWorks()),
                    const SizedBox(height: 16),
                  ] else if (profile == null)
                    const _SkeletonCard()
                  else if (isInGracePeriod)
                    RepaintBoundary(
                      child: _GracePeriodCard(
                        executedAt: controller.protocolExecutedAt,
                        graceEndDate: controller.graceEndDate,
                        graceExpired: controller.graceExpired,
                        dateFormat: _dateFormat,
                      ),
                    )
                  else
                    RepaintBoundary(
                      child: _TimerCard(
                        profile: profile,
                        dateFormat: _dateFormat,
                        isLoading: controller.isLoading || controller.deliveryInProgress,
                        errorMessage: controller.errorMessage,
                        isPro: isPro,
                        isLifetime: isLifetime,
                        hasVaultEntries: controller.hasVaultEntries,
                        onTimerChanged: (days) =>
                            controller.updateTimerDays(days),
                      ),
                    ),

                  if (profile != null && !controller.isScheduledMode) ...[
                  const SizedBox(height: 24),

                  // Soul Fire — greyed out & non-interactive during grace
                  IgnorePointer(
                    ignoring: isInGracePeriod,
                    child: AnimatedOpacity(
                      opacity: isInGracePeriod ? 0.28 : 1.0,
                      duration: const Duration(milliseconds: 350),
                      child: Column(
                        children: [
                          Center(
                            child: RepaintBoundary(
                              child: TickerMode(
                                enabled:
                                    ModalRoute.of(context)?.isCurrent ?? true,
                                child: Builder(builder: (context) {
                                  final tp = context.watch<ThemeProvider>();
                                  return SoulFireButton(
                                  styleId: tp.soulFireId,
                                  enabled:
                                      !isInGracePeriod &&
                                      !controller.deliveryInProgress &&
                                      !controller.isLoading,
                                  onConfirmed: () async {
                                    final result = await controller
                                        .manualCheckIn();
                                    if (!context.mounted) return;
                                    switch (result) {
                                      case CheckInResult.success:
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(const SnackBar(
                                          content: Text('Signal Verified.'),
                                        ));
                                        break;
                                      case CheckInResult.cooldown:
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(const SnackBar(
                                          content: Text('Vault Secure.'),
                                        ));
                                        break;
                                      case CheckInResult.error:
                                        ScaffoldMessenger.of(context).showSnackBar(
                                          const SnackBar(content: Text('Check-in could not be confirmed. Refresh and try again.')),
                                        );
                                        break;
                                    }
                                  },
                                );
                                }),
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Center(
                            child: Text(
                              'Hold to verify your signal',
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: Colors.white60,
                                    letterSpacing: 1.1,
                                  ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  ],

                  if (profile == null) ...[
                  const SizedBox(height: 28),
                  const _SkeletonCard(),
                  ] else ...[
                  const SizedBox(height: 28),
                  // Vault — View All always works, Add Entry disabled during grace
                  RepaintBoundary(
                    child: Builder(
                      builder: (context) {
                        final maxEntries = VaultController.maxEntriesFor(isPro: isPro, isLifetime: isLifetime);
                        final atLimit = controller.totalSlotCount >= maxEntries;
                        final tierName = isLifetime ? 'Lifetime' : (isPro ? 'Pro' : 'Free');
                        return _VaultSummaryCard(
                          entryCount: controller.vaultEntryCount,
                          isLoading: controller.isLoading,
                          disabledReason: isInGracePeriod
                              ? null
                              : atLimit
                                  ? isLifetime
                                      ? 'Lifetime plan maximum reached ($maxEntries entries).'
                                      : '$tierName plan allows up to $maxEntries entries. Upgrade to add more.'
                                  : null,
                          onViewAll: () {
                            Navigator.push(
                              context,
                              PremiumPageRoute(
                                page: MyVaultPage(
                                  userId: widget.userId,
                                  readOnly: isInGracePeriod,
                                  isScheduledMode: controller.isScheduledMode,
                                ),
                              ),
                            ).then((_) {
                              if (context.mounted) {
                                context.read<HomeController>().refreshVaultStatus();
                              }
                            });
                          },
                          onAdd: isInGracePeriod || atLimit
                              ? null
                              : () async {
                                  final created = await openVaultEntryEditor(
                                    context,
                                    userId: widget.userId,
                                    isPro: isPro,
                                    isLifetime: isLifetime,
                                    isScheduledMode: controller.isScheduledMode,
                                  );
                                  if (created && context.mounted) {
                                    context
                                        .read<HomeController>()
                                        .refreshVaultStatus();
                                  }
                                },
                        );
                      },
                    ),
                  ),
                  ], // profile != null
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _HeaderRow extends StatelessWidget {
  const _HeaderRow({
    required this.isPro,

    required this.isLifetime,

    required this.onMenu,
  });

  final bool isPro;

  final bool isLifetime;

  final VoidCallback onMenu;

  @override
  Widget build(BuildContext context) {
    final td = context.read<ThemeProvider>().themeData;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,

      children: [
        Container(
          decoration: BoxDecoration(
            color: td.accentGlow.withValues(alpha: 0.06),

            borderRadius: BorderRadius.circular(14),

            border: Border.all(
              color: td.accentGlow.withValues(alpha: 0.15),
            ),
          ),

          child: IconButton(
            onPressed: onMenu,

            icon: const Icon(Icons.menu),

            tooltip: 'Menu',
          ),
        ),

        const SizedBox(width: 12),

        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,

            children: [
              Text(
                'Afterword',

                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,

                  letterSpacing: 1.3,
                ),

                overflow: TextOverflow.ellipsis,
              ),

              const SizedBox(height: 2),

              Text(
                'Signal-secure vault',

                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: Colors.white60),

                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),

        const SizedBox(width: 8),

        _PlanChip(isPro: isPro, isLifetime: isLifetime),
      ],
    );
  }
}

class _PlanChip extends StatelessWidget {
  const _PlanChip({required this.isPro, required this.isLifetime});

  final bool isPro;

  final bool isLifetime;

  @override
  Widget build(BuildContext context) {
    final label = isLifetime
        ? 'Lifetime'
        : isPro
        ? 'Pro'
        : 'Free';

    final icon = isLifetime
        ? Icons.workspace_premium
        : isPro
        ? Icons.stars
        : Icons.lock_outline;

    final gradient = isLifetime
        ? const LinearGradient(colors: [Color(0xFF5BC0B4), Color(0xFF7ED9CE)])
        : isPro
        ? const LinearGradient(colors: [Color(0xFFFFB85C), Color(0xFFFFD18A)])
        : null;

    final textColor = (isPro || isLifetime) ? const Color(0xFF1B1410) : null;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),

      decoration: BoxDecoration(
        color: gradient == null ? Colors.white10 : null,

        gradient: gradient,

        borderRadius: BorderRadius.circular(999),

        border: Border.all(
          color: gradient == null ? Colors.white24 : Colors.transparent,
        ),
      ),

      child: Row(
        mainAxisSize: MainAxisSize.min,

        children: [
          Icon(
            icon,

            size: 14,

            color: textColor ?? Theme.of(context).colorScheme.secondary,
          ),

          const SizedBox(width: 6),

          Text(
            label,

            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: textColor ?? Colors.white70,
              letterSpacing: 0.8,
            ),
          ),
        ],
      ),
    );
  }
}

class _TimerCard extends StatefulWidget {
  const _TimerCard({
    required this.profile,

    required this.dateFormat,

    required this.isLoading,

    this.errorMessage,

    required this.isPro,

    required this.isLifetime,

    required this.hasVaultEntries,

    required this.onTimerChanged,
  });

  final Profile? profile;

  final DateFormat dateFormat;

  final bool isLoading;

  final String? errorMessage;

  final bool isPro;

  final bool isLifetime;

  final bool hasVaultEntries;

  final ValueChanged<int> onTimerChanged;

  @override
  State<_TimerCard> createState() => _TimerCardState();
}

class _TimerCardState extends State<_TimerCard> {
  bool _showLongTimerWarning = false;
  Timer? _warningTimer;
  Timer? _ticker;

  int get _minDays => widget.isPro || widget.isLifetime ? 7 : 30;
  int get _maxDays => widget.isLifetime
      ? 3650
      : widget.isPro
      ? 365
      : 30;
  bool get _canAdjust => widget.isPro || widget.isLifetime;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _warningTimer?.cancel();
    super.dispose();
  }

  void _openTimerPicker() {
    final profile = widget.profile;
    if (profile == null) return;
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _TimerPickerSheet(
        currentDays: profile.timerDays,
        minDays: _minDays,
        maxDays: _maxDays,
        isLifetime: widget.isLifetime,
        onConfirm: (days) {
          Navigator.pop(context);
          if (days != profile.timerDays) {
            widget.onTimerChanged(days);
            if (days >= 365) {
              _warningTimer?.cancel();
              setState(() => _showLongTimerWarning = true);
              _warningTimer = Timer(const Duration(seconds: 5), () {
                if (mounted) setState(() => _showLongTimerWarning = false);
              });
            } else {
              _warningTimer?.cancel();
              if (_showLongTimerWarning) {
                setState(() => _showLongTimerWarning = false);
              }
            }
          }
        },
      ),
    );
  }

  String _fmtDays(int d) {
    if (d >= 365) {
      final y = d ~/ 365;
      final r = d % 365;
      if (r == 0) return '$y ${y == 1 ? 'year' : 'years'}';
      return '$y${y == 1 ? 'yr' : 'yrs'}, $r days';
    }
    return '$d days';
  }

  @override
  Widget build(BuildContext context) {
    final resolvedProfile = widget.profile;

    if (resolvedProfile == null) {
      // Fixed-height skeleton prevents CLS (layout jump) when data loads
      return _SurfaceCard(
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 160),

          child: Padding(
            padding: const EdgeInsets.all(20),

            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,

              children: [
                Text(
                  widget.isLoading
                      ? 'Syncing your timer...'
                      : widget.errorMessage != null
                      ? 'Unable to sync timer'
                      : 'Syncing your timer...',

                  style: Theme.of(context).textTheme.bodyMedium,
                ),

                const SizedBox(height: 8),

                if (widget.errorMessage != null && !widget.isLoading)
                  Text(
                    'Pull down to retry or restart the app.',

                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: Colors.white54),
                  )
                else
                  const LinearProgressIndicator(),
              ],
            ),
          ),
        ),
      );
    }

    final theme = Theme.of(context);

    final remaining = resolvedProfile.timeRemaining;

    final days = remaining.inDays;

    final hours = remaining.inHours.remainder(24);

    final vaultEmpty = !widget.hasVaultEntries;

    final minutes = remaining.inMinutes.remainder(60);

    final timerLabel = vaultEmpty
        ? '${resolvedProfile.timerDays} days'
        : remaining <= Duration.zero
        ? 'Expired'
        : days > 0
        ? (days == 1 ? '1 day' : '$days days')
        : hours > 0
        ? '${hours}h ${minutes}m'
        : minutes > 0 ? '${minutes}m remaining' : '<1m remaining';

    final timerSub = vaultEmpty
        ? null
        : remaining <= Duration.zero
        ? 'Awaiting delivery confirmation'
        : days > 0 && hours > 0
        ? '+ ${hours}h ${minutes}m'
        : null;

    final statusMessage = vaultEmpty
        ? 'Standby'
        : remaining <= Duration.zero
        ? 'Timer elapsed'
        : resolvedProfile.status.toLowerCase() == 'active'
        ? 'Protocol secure'
        : 'Protocol executed';

    final td = context.watch<ThemeProvider>().themeData;
    final activeColor = td.statusChipColor ?? theme.colorScheme.secondary;
    final statusColor = vaultEmpty
        ? Colors.white38
        : remaining > Duration.zero && resolvedProfile.status.toLowerCase() == 'active'
        ? activeColor
        : theme.colorScheme.error;

    final totalSeconds = resolvedProfile.timerDays * 24 * 60 * 60;

    final remainingSeconds = remaining.inSeconds.clamp(0, totalSeconds.toInt());

    final progress = vaultEmpty
        ? 1.0
        : totalSeconds == 0
        ? 0.0
        : remainingSeconds / totalSeconds.toDouble();

    final currentDays = resolvedProfile.timerDays;

    return _SurfaceCard(
      child: Padding(
        padding: const EdgeInsets.all(20),

        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,

          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,

              children: [
                Flexible(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),

                    decoration: BoxDecoration(
                      color: statusColor.withValues(alpha: 0.18),

                      borderRadius: BorderRadius.circular(999),

                      border: Border.all(
                        color: statusColor.withValues(alpha: 0.4),
                      ),
                    ),

                    child: Text(
                      statusMessage.toUpperCase(),

                      style: theme.textTheme.labelSmall?.copyWith(
                        color: statusColor,

                        letterSpacing: 1.6,
                      ),

                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),

                const SizedBox(width: 8),

                Text(
                  'Cycle ${resolvedProfile.timerDays}d',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: Colors.white54,
                  ),
                ),
              ],
            ),

            const SizedBox(height: 14),

            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,

              textBaseline: TextBaseline.alphabetic,

              children: [
                Text(
                  timerLabel,

                  style: theme.textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w700,

                    letterSpacing: -0.5,
                  ),
                ),

                if (timerSub != null) ...[
                  const SizedBox(width: 8),

                  Flexible(
                    child: Text(
                      timerSub,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: Colors.white54,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ],
            ),

            const SizedBox(height: 14),

            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: _EasterEggTimerBar(
                progress: progress.clamp(0, 1).toDouble(),
              ),
            ),

            const SizedBox(height: 12),

            Text(
              'Deadline: ${widget.dateFormat.format(resolvedProfile.deadline)}',

              style: theme.textTheme.bodySmall?.copyWith(color: Colors.white60),
            ),

            const SizedBox(height: 4),

            Text(
              'Last check-in: ${widget.dateFormat.format(resolvedProfile.lastCheckIn.toLocal())}',

              style: theme.textTheme.bodySmall?.copyWith(color: Colors.white54),
            ),

            // --- Timer settings section ---
            const SizedBox(height: 16),
            Divider(color: Colors.white12, height: 1),
            const SizedBox(height: 14),

            if (!widget.hasVaultEntries) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.secondary.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: theme.colorScheme.secondary.withValues(alpha: 0.25),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.info_outline,
                      size: 16,
                      color: theme.colorScheme.secondary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Vault is empty — timer has no effect until you add an entry.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.secondary,
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],

            if (_canAdjust) ...[
              Row(
                children: [
                  Icon(Icons.timer_outlined, size: 16, color: Colors.white54),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'Timer: ${_fmtDays(currentDays)}',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  TextButton.icon(
                    onPressed: widget.isLoading ? null : _openTimerPicker,
                    icon: const Icon(Icons.tune, size: 16),
                    label: const Text('Adjust'),
                    style: TextButton.styleFrom(
                      foregroundColor: theme.colorScheme.primary,
                      textStyle: theme.textTheme.labelMedium,
                    ),
                  ),
                ],
              ),
              if (_showLongTimerWarning) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.error.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: theme.colorScheme.error.withValues(alpha: 0.25),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: theme.colorScheme.error,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Time Capsule mode — beneficiaries won\'t receive '
                          'anything until the full duration passes.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.error,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ] else ...[
              Row(
                children: [
                  const Icon(
                    Icons.lock_outline,
                    size: 14,
                    color: Colors.white38,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Fixed at 30 days · Upgrade to customize',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: Colors.white38,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _TimerPickerSheet extends StatefulWidget {
  const _TimerPickerSheet({
    required this.currentDays,
    required this.minDays,
    required this.maxDays,
    required this.isLifetime,
    required this.onConfirm,
  });

  final int currentDays;
  final int minDays;
  final int maxDays;
  final bool isLifetime;
  final ValueChanged<int> onConfirm;

  @override
  State<_TimerPickerSheet> createState() => _TimerPickerSheetState();
}

class _TimerPickerSheetState extends State<_TimerPickerSheet> {
  late double _sliderValue;

  @override
  void initState() {
    super.initState();
    _sliderValue = widget.currentDays.toDouble().clamp(
      widget.minDays.toDouble(),
      widget.maxDays.toDouble(),
    );
  }

  int get _selectedDays => _sliderValue.round();

  String _fmtDays(int d) {
    if (d >= 365) {
      final y = d ~/ 365;
      final r = d % 365;
      if (r == 0) return '$y ${y == 1 ? 'year' : 'years'}';
      return '$y${y == 1 ? 'yr' : 'yrs'}, $r days';
    }
    return '$d days';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final range = widget.maxDays - widget.minDays;
    final divisions = range > 500 ? (range ~/ 5) : range;

    return SafeArea(
      top: false,
      child: Container(
        decoration: BoxDecoration(
          color: context.watch<ThemeProvider>().themeData.cardGradientStart,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        ),
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'Adjust Timer',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Set how long before protocol executes',
              style: theme.textTheme.bodySmall?.copyWith(color: Colors.white38),
            ),
            const SizedBox(height: 28),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.04),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Colors.white10),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _fmtDays(_selectedDays),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.3,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 24),
            Row(
              children: [
                Text(
                  _fmtDays(widget.minDays),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: Colors.white30,
                    fontSize: 10,
                  ),
                ),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 4,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 8,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 18,
                      ),
                      activeTrackColor: theme.colorScheme.primary,
                      inactiveTrackColor: Colors.white10,
                      thumbColor: Colors.white,
                      overlayColor: theme.colorScheme.primary.withValues(
                        alpha: 0.12,
                      ),
                    ),
                    child: Slider(
                      min: widget.minDays.toDouble(),
                      max: widget.maxDays.toDouble(),
                      divisions: divisions,
                      value: _sliderValue,
                      onChanged: (v) => setState(() => _sliderValue = v),
                    ),
                  ),
                ),
                Text(
                  _fmtDays(widget.maxDays),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: Colors.white30,
                    fontSize: 10,
                  ),
                ),
              ],
            ),
            if (_selectedDays >= 365) ...[
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.error.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: theme.colorScheme.error.withValues(alpha: 0.25),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 16,
                      color: theme.colorScheme.error,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Beneficiaries won\'t receive anything until the '
                        'full ${_fmtDays(_selectedDays)} duration passes.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () => widget.onConfirm(_selectedDays),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                child: Text('Set to ${_fmtDays(_selectedDays)}'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SkeletonCard extends StatelessWidget {
  const _SkeletonCard();

  @override
  Widget build(BuildContext context) {
    return _SurfaceCard(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 100,
              height: 24,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.04),
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            const SizedBox(height: 16),
            Container(
              width: 160,
              height: 28,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.03),
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              height: 6,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.03),
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SurfaceCard extends StatelessWidget {
  const _SurfaceCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final td = context.watch<ThemeProvider>().themeData;
    final glowColor = td.cardBorderGlow;

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,

          end: Alignment.bottomRight,

          colors: [td.cardGradientStart, td.cardGradientEnd],
        ),

        borderRadius: BorderRadius.circular(22),

        border: Border.all(
          color: glowColor ?? td.dividerColor,
          width: glowColor != null ? 1.2 : 1.0,
        ),

        boxShadow: [
          if (glowColor != null)
            BoxShadow(
              color: glowColor,
              blurRadius: 16,
              spreadRadius: -2,
            ),
          BoxShadow(
            color: td.accentGlow.withValues(alpha: 0.08),

            blurRadius: 24,

            spreadRadius: -4,
          ),

          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),

            blurRadius: 18,

            offset: const Offset(0, 12),
          ),
        ],
      ),

      child: ClipRRect(borderRadius: BorderRadius.circular(22), child: child),
    );
  }
}

class _EasterEggTimerBar extends StatelessWidget {
  const _EasterEggTimerBar({required this.progress});
  final double progress;

  @override
  Widget build(BuildContext context) {
    final td = context.watch<ThemeProvider>().themeData;
    final ringColors = td.timerRingColors;

    if (ringColors == null) {
      return LinearProgressIndicator(
        value: progress,
        minHeight: 6,
        backgroundColor: Colors.white.withValues(alpha: 0.06),
      );
    }

    // Easter-egg gradient timer bar
    return SizedBox(
      height: 6,
      child: Stack(
        children: [
          // Background track
          Container(
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(999),
            ),
          ),
          // Gradient fill
          FractionallySizedBox(
            widthFactor: progress,
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(colors: ringColors),
                borderRadius: BorderRadius.circular(999),
                boxShadow: [
                  BoxShadow(
                    color: ringColors.first.withValues(alpha: 0.4),
                    blurRadius: 6,
                    spreadRadius: -1,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _VaultSummaryCard extends StatelessWidget {
  const _VaultSummaryCard({
    required this.entryCount,
    required this.isLoading,
    required this.onViewAll,
    this.onAdd,
    this.disabledReason,
  });

  final int entryCount;
  final bool isLoading;
  final VoidCallback onViewAll;
  final VoidCallback? onAdd;
  final String? disabledReason;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return _SurfaceCard(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        theme.colorScheme.primary.withValues(alpha: 0.15),
                        theme.colorScheme.primary.withValues(alpha: 0.05),
                      ],
                    ),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: theme.colorScheme.primary.withValues(alpha: 0.20),
                    ),
                  ),
                  child: Icon(
                    Icons.lock_outline,
                    size: 18,
                    color: theme.colorScheme.primary,
                  ),
                ),
                const SizedBox(width: 10),
                Text('Vault', style: theme.textTheme.titleMedium),
                const SizedBox(width: 10),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '$entryCount',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const Spacer(),
                Flexible(
                  child: TextButton(
                    onPressed: onViewAll,
                    child: const Text('View All →'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              entryCount == 0
                  ? 'Your vault is empty. Add a secure message.'
                  : '$entryCount encrypted ${entryCount == 1 ? 'entry' : 'entries'} stored.',
              style: theme.textTheme.bodySmall?.copyWith(color: Colors.white60),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: isLoading ? null : onAdd,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('Add Entry'),
              ),
            ),
            if (disabledReason != null && onAdd == null) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(
                    Icons.lock_outline,
                    size: 14,
                    color: Colors.white38,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      disabledReason!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: Colors.white38,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _TimeCapsuleHowItWorks extends StatelessWidget {
  const _TimeCapsuleHowItWorks();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;

    return _SurfaceCard(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(Icons.lightbulb_outline, size: 14, color: primary),
                ),
                const SizedBox(width: 10),
                Text(
                  'HOW IT WORKS',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: primary.withValues(alpha: 0.9),
                    letterSpacing: 1.4,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            _HowItWorksStep(number: '1', text: 'Create a vault and pick a delivery date.', theme: theme),
            const SizedBox(height: 10),
            _HowItWorksStep(number: '2', text: 'Your message is encrypted on-device.', theme: theme),
            const SizedBox(height: 10),
            _HowItWorksStep(number: '3', text: 'On that date, your recipient gets a secure link.', theme: theme),
          ],
        ),
      ),
    );
  }
}

class _HowItWorksStep extends StatelessWidget {
  const _HowItWorksStep({required this.number, required this.text, required this.theme});
  final String number;
  final String text;
  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 20,
          height: 20,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.12),
            shape: BoxShape.circle,
          ),
          child: Text(
            number,
            style: TextStyle(
              color: theme.colorScheme.primary,
              fontSize: 10,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              color: Colors.white54,
              fontSize: 12,
              height: 1.3,
            ),
          ),
        ),
      ],
    );
  }
}

class _TimeCapsuleCard extends StatefulWidget {
  const _TimeCapsuleCard({
    required this.theme,
    required this.controller,
    required this.isPro,
    required this.isLifetime,
  });

  final AppThemeData theme;
  final HomeController controller;
  final bool isPro;
  final bool isLifetime;

  @override
  State<_TimeCapsuleCard> createState() => _TimeCapsuleCardState();
}

class _TimeCapsuleCardState extends State<_TimeCapsuleCard> {
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && widget.controller.nextScheduledAt != null &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
          ModalRoute.of(context)?.isCurrent == true) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  /// Progress for the next delivery: 1.0 = just created, 0.0 = delivery imminent.
  /// Based on time remaining from now to scheduled delivery.
  double _deliveryProgress(HomeController c) {
    final scheduledAt = c.nextScheduledAt;
    final createdAt = c.nextScheduledCreatedAt;
    if (scheduledAt == null || createdAt == null) return 0.0;
    final now = DateTime.now();
    final totalSpan = scheduledAt.difference(createdAt).inSeconds;
    if (totalSpan <= 0) return 0.0;
    final remaining = scheduledAt.difference(now).inSeconds;
    return (remaining / totalSpan).clamp(0.0, 1.0);
  }

  String _nextDeliveryLabel(DateTime? nextAt) {
    if (widget.controller.deliveryInProgress) return 'Sending';
    if (nextAt == null) return 'No deliveries scheduled';
    return deliveryCountdown(nextAt, DateTime.now());
  }

  @override
  Widget build(BuildContext context) {
    final flutterTheme = Theme.of(context);
    final primary = flutterTheme.colorScheme.primary;
    final controller = widget.controller;
    final maxEntries = VaultController.maxEntriesFor(
      isPro: widget.isPro, isLifetime: widget.isLifetime,
    );
    final entryCount = controller.vaultEntryCount;
    final sentCount = controller.sentEntryCount;
    final nextAt = controller.nextScheduledAt;
    final nextCount = controller.nextScheduledCount;
    final hasEntries = entryCount > 0 || controller.deliveryInProgress;

    final td = context.watch<ThemeProvider>().themeData;
    final activeColor = td.statusChipColor ?? flutterTheme.colorScheme.secondary;
    final statusLabel = controller.deliveryInProgress
        ? 'SENDING'
        : !hasEntries ? 'STANDBY' : 'CAPSULES SEALED';
    final statusColor = !hasEntries ? Colors.white38 : activeColor;

    return _SurfaceCard(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Status chip row
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: statusColor.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: statusColor.withValues(alpha: 0.4)),
                    ),
                    child: Text(
                      statusLabel,
                      style: flutterTheme.textTheme.labelSmall?.copyWith(
                        color: statusColor,
                        letterSpacing: 1.6,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.schedule_send, size: 14, color: primary.withValues(alpha: 0.7)),
                    const SizedBox(width: 4),
                    Text(
                      'Time Capsule',
                      style: flutterTheme.textTheme.labelSmall?.copyWith(
                        color: Colors.white54,
                      ),
                    ),
                  ],
                ),
              ],
            ),

            const SizedBox(height: 14),

            // Next delivery headline
            if (!hasEntries)
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  _nextDeliveryLabel(nextAt),
                  style: flutterTheme.textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.5,
                  ),
                ),
              )
            else
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Flexible(
                    child: Text(
                      _nextDeliveryLabel(nextAt),
                      style: flutterTheme.textTheme.headlineMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.5,
                      ),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                  if (nextAt != null && !controller.deliveryInProgress && nextAt.isAfter(DateTime.now())) ...[
                    const SizedBox(width: 8),
                    Text(
                      nextCount > 1 ? '$nextCount deliveries' : 'next delivery',
                      style: flutterTheme.textTheme.bodySmall?.copyWith(
                        color: Colors.white54,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ),

            const SizedBox(height: 14),

            // Time-based progress bar: fills as delivery date approaches
            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: _EasterEggTimerBar(
                progress: _deliveryProgress(controller),
              ),
            ),

            const SizedBox(height: 12),

            // Stats row
            Wrap(
              runSpacing: 6,
              children: [
                _CapsuleStatChip(
                  icon: Icons.lock_outline,
                  label: '$entryCount active',
                  color: primary,
                ),
                const SizedBox(width: 8),
                if (sentCount > 0) ...[
                  _CapsuleStatChip(
                    icon: Icons.check_circle_outline,
                    label: '$sentCount delivered',
                    color: activeColor,
                  ),
                  const SizedBox(width: 8),
                ],
                _CapsuleStatChip(
                  icon: Icons.all_inclusive,
                  label: '$maxEntries max',
                  color: Colors.white38,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _CapsuleStatChip extends StatelessWidget {
  const _CapsuleStatChip({
    required this.icon,
    required this.label,
    required this.color,
  });
  final IconData icon;
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 12, color: color),
        const SizedBox(width: 4),
        Text(
          label,
          style: TextStyle(
            color: color,
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}
