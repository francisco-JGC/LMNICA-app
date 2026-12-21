import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';
import '../../../../core/di/injection.dart';
import '../../../../core/session/current_user.dart';
import '../../../../core/utils/currency.dart';
import '../../../../core/utils/prize.dart';
import '../../../../core/utils/time_format.dart';
import '../../../game_prizes/domain/entities/effective_game_prize.dart';
import '../../../game_prizes/presentation/state/effective_game_prizes_provider.dart';
import '../../../printer/domain/entities/ticket_payload.dart';
import '../../../printer/presentation/state/printer_controller.dart';
import '../../../sale_limits/domain/repositories/sale_limits_repository.dart';
import '../../../sale_limits/presentation/state/sale_limit_availability_provider.dart';
import '../../../sale_limits/presentation/widgets/sale_limits_banner.dart';
import '../../../sale_points/presentation/state/active_sale_point_controller.dart';
import '../../../sales/domain/entities/bet.dart';
import '../../../sales/domain/entities/date_bet.dart';
import '../../../sales/presentation/state/cart_controller.dart';
import '../../../sales/presentation/state/cart_state.dart';
import '../../../sales/presentation/state/combo_cart_controller.dart';
import '../../../sales/presentation/state/combo_cart_state.dart';
import '../../../sales/presentation/state/date_cart_controller.dart';
import '../../../sales/presentation/state/date_cart_state.dart';
import '../../../sales/presentation/state/form_reset_provider.dart';
import '../../../sales/presentation/state/gana3_cart_controller.dart';
import '../../../sales/presentation/state/gana3_cart_state.dart';
import '../../../sales/presentation/widgets/bet_tile.dart';
import '../../../sales/presentation/widgets/combo_bet_tile.dart';
import '../../../sales/presentation/widgets/combo_line_form.dart';
import '../../../sales/presentation/widgets/combo_random_form.dart';
import '../../../sales/presentation/widgets/date_bet_tile.dart';
import '../../../sales/presentation/widgets/date_line_form.dart';
import '../../../sales/presentation/widgets/gana3_bet_tile.dart';
import '../../../sales/presentation/widgets/gana3_line_form.dart';
import '../../../sales/presentation/widgets/gana3_random_form.dart';
import '../../../sales/presentation/widgets/line_form.dart';
import '../../../sales/presentation/widgets/quick_bet_form.dart';
import '../../../sales/presentation/widgets/quick_combo_bet_form.dart';
import '../../../sales/presentation/widgets/quick_date_bet_form.dart';
import '../../../sales/presentation/widgets/quick_gana3_bet_form.dart';
import '../../../sales/presentation/widgets/random_form.dart';
import '../../../schedules/presentation/state/available_draws_provider.dart';
import '../../../schedules/presentation/state/game_draw_times_provider.dart';
import '../../../schedules/presentation/state/game_lock_controller.dart';
import '../../../schedules/presentation/widgets/game_lock_gate.dart';
import '../../../settings/domain/entities/billing_method.dart';
import '../../../settings/presentation/state/settings_controller.dart';
import '../../../tickets/domain/entities/create_ticket_request.dart';
import '../../../tickets/domain/entities/ticket_receipt.dart';
import '../../../tickets/domain/usecases/create_ticket.dart';
import '../../../whatsapp_billing/presentation/services/ticket_image_share_service.dart';
import '../../domain/entities/game.dart';
import '../../domain/entities/game_type.dart';
import '../state/games_controller.dart';

/// Extra object passed when navigating to `/juegos/:gameId` with pre-filled
/// lines from a "repeat ticket" action.
class GameDetailArgs {
  const GameDetailArgs({this.game, this.initialLines = const []});

  final Game? game;

  /// Raw label+amount pairs from an existing ticket to pre-load into the cart.
  final List<({String label, int amount})> initialLines;
}

/// True mientras un `_persistAndPrint` está en curso — desde el momento en
/// que el botón se toca hasta que termina (o falla). Cubre la ventana entre
/// el click y `printerState.isPrinting` prendiéndose adentro de
/// `printer_controller.printTicket()`, durante la cual el usuario podría
/// pulsar el botón dos veces y crear tickets duplicados en el backend.
class TicketSubmittingController extends Notifier<bool> {
  @override
  bool build() => false;

  void setValue(bool value) => state = value;
}

final ticketSubmittingProvider =
    NotifierProvider<TicketSubmittingController, bool>(
  TicketSubmittingController.new,
);

/// Guard duro sincrónico contra reentradas de `_persistAndPrint`. Vive
/// paralelo al Notifier porque el rebuild del widget que deshabilita el
/// botón es asíncrono — un doble tap muy rápido puede colar la segunda
/// llamada antes de que el UI vea el estado nuevo. Este bool no depende
/// del ciclo de Flutter/Riverpod, solo del event loop de Dart, así que
/// dos taps back-to-back en el mismo micro-turno también quedan cubiertos.
bool _submissionInFlight = false;

/// Huella de la venta en curso. `_persistAndPrint` la libera SIEMPRE en su
/// `finally`, así ninguna excepción puede dejarla colgada en el cache.
///
/// Antes solo se borraba en los caminos de salida "felices": si la
/// impresión lanzaba, la entrada sobrevivía toda la sesión y la siguiente
/// venta idéntica la absorbía la idempotencia del backend — se reimprimía
/// el boleto viejo y la venta nueva se perdía.
String? _inFlightFingerprint;

/// Única excepción a lo anterior: cuando la llamada al backend falló no
/// sabemos si el boleto llegó a crearse, así que la huella debe SOBREVIVIR
/// para que el reintento reuse el mismo `clientRequestId` y el backend
/// dedupe. La caducidad de `_kPendingRequestTtl` la limpia igual.
bool _keepInFlightFingerprint = false;

/// UUID v4 generator compartido — barato de instanciar pero reutilizamos
/// para no crear un `Random` nuevo por venta.
const _uuid = Uuid();

/// Cache de `clientRequestId` por "huella" del carrito (game + sucursal +
/// drawAt + números). Sirve de segunda capa de defensa contra duplicados
/// cuando algo falla DESPUÉS de que se creó el ticket en el backend
/// (típicamente: el plugin BT reporta connect exitoso pero el writeBytes
/// falla porque el socket estaba muerto). Ver `_persistAndPrintInner`.
///
/// Ciclo de vida de una entrada:
///   1. Primer intento con esa huella → generamos UUID, lo cacheamos, lo
///      mandamos al backend en el body.
///   2. Retries con la MISMA huella (mismos números, mismo sorteo) → el
///      backend dedupea vía `client_request_id` UNIQUE. Nunca hay dos
///      registros contables.
///   3. Al completar exitosamente el flujo (impresión OK) → limpiamos la
///      entrada. La próxima venta con los mismos números será un ticket
///      nuevo (potencialmente otro cliente).
///
/// Sin este cache, un intento fallido + retry generaba dos UUIDs distintos
/// y por lo tanto dos tickets distintos en el backend — el efecto que el
/// vendedor reportaba como "boleto duplicado".
class _PendingRequest {
  const _PendingRequest(this.id, this.at);

  final String id;

  /// Cuándo se generó. La reutilización CADUCA: la huella existe para
  /// cubrir un reintento inmediato del mismo intento de venta, no una
  /// venta real hecha minutos después. Sin caducidad, una entrada que
  /// quedó colgada seguía absorbiendo ventas legítimas por el resto de la
  /// sesión.
  final DateTime at;
}

/// Cuánto vale una huella. Un reintento manual tras un fallo de impresión
/// ocurre en segundos; pasado este tiempo cualquier venta idéntica es una
/// venta nueva y debe generar su propio boleto.
const Duration _kPendingRequestTtl = Duration(seconds: 60);

final Map<String, _PendingRequest> _pendingRequestIdByFingerprint =
    <String, _PendingRequest>{};

/// Huella determinística del carrito para dedupear reintentos del mismo
/// contenido. Deliberadamente NO incluye `client` porque el vendedor
/// puede modificarlo entre reintentos sin cambiar la "venta" desde el
/// punto de vista contable.
String _cartFingerprint({
  required String gameId,
  required String salePointId,
  required DateTime? drawAt,
  required List<_RequestLine> lines,
  required String? client,
}) {
  final sortedLines = lines
      .map((l) => '${l.label}|${l.amount}|${l.subGameId ?? ''}')
      .toList()
    ..sort();
  // El CLIENTE forma parte de la huella. Sin él, dos personas distintas
  // apostando lo mismo al mismo sorteo en la misma sucursal compartían
  // `clientRequestId`: la segunda venta la absorbía la idempotencia del
  // backend y se reimprimía el boleto de la primera. Una venta se perdía.
  final normalizedClient = (client ?? '').trim().toLowerCase();
  return '$gameId|$salePointId|${drawAt?.toIso8601String() ?? ''}'
      '|$normalizedClient|${sortedLines.join(',')}';
}

class GameDetailPage extends ConsumerStatefulWidget {
  const GameDetailPage({
    required this.gameId,
    this.game,
    this.initialLines = const [],
    super.key,
  });

  final String gameId;
  final Game? game;

  /// Pre-fills the cart with these label+amount pairs on first render.
  final List<({String label, int amount})> initialLines;

  @override
  ConsumerState<GameDetailPage> createState() => _GameDetailPageState();
}

class _GameDetailPageState extends ConsumerState<GameDetailPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.invalidate(availableDrawsProvider(widget.gameId));
      ref.invalidate(gameDrawTimesProvider(widget.gameId));
      _preloadCart();
    });
  }

  void _preloadCart() {
    final lines = widget.initialLines;
    final game = widget.game;
    if (lines.isEmpty || game == null) return;

    // Clear any leftover cart state before preloading the repeated ticket so
    // items don't accumulate on top of a previous session's bets.
    switch (game.type) {
      case GameType.regular:
        ref.read(cartControllerProvider(game.id).notifier).clear();
      case GameType.threeDigit:
        ref.read(gana3CartControllerProvider(game.id).notifier).clear();
      case GameType.fourDigit:
        final preloadClearMultiplier = ref.read(effectiveGamePrizeForGameProvider(game.id))?.exactMultiplier ?? game.exactMultiplier ?? kComboMultiplier;
        ref.read(comboCartControllerProvider((game.id, preloadClearMultiplier)).notifier).clear();
      case GameType.date:
        ref.read(dateCartControllerProvider(game.id).notifier).clear();
      case GameType.multiSorteo:
        break;
    }

    switch (game.type) {
      case GameType.regular:
        final bets = lines
            .map((l) {
              final n = int.tryParse(l.label.trim());
              return (n != null && n >= 0 && n <= 99)
                  ? Bet(number: n, amount: l.amount)
                  : null;
            })
            .whereType<Bet>()
            .toList();
        if (bets.isNotEmpty) {
          ref.read(cartControllerProvider(game.id).notifier).addBets(bets);
        }
      case GameType.threeDigit:
        final ctrl = ref.read(gana3CartControllerProvider(game.id).notifier);
        for (final l in lines) {
          final raw = l.label.trim();
          // Fácil bets are stored as "234 (F)"; exact bets as plain "234".
          final isFacil = raw.toUpperCase().contains('(F)');
          final numStr =
              raw.replaceAll(RegExp(r'\(F\)', caseSensitive: false), '').trim();
          final n = int.tryParse(numStr);
          if (n != null && n >= 0 && n <= 999) {
            ctrl.addSingle(number: n, amount: l.amount, isExact: !isFacil);
          }
        }
      case GameType.fourDigit:
        final preloadMultiplier = ref.read(effectiveGamePrizeForGameProvider(game.id))?.exactMultiplier ?? game.exactMultiplier ?? kComboMultiplier;
        final ctrl = ref.read(comboCartControllerProvider((game.id, preloadMultiplier)).notifier);
        for (final l in lines) {
          final n = int.tryParse(l.label.trim());
          if (n != null && n >= 0 && n <= 9999) {
            ctrl.addSingle(number: n, amount: l.amount);
          }
        }
      case GameType.date:
        final ctrl = ref.read(dateCartControllerProvider(game.id).notifier);
        for (final l in lines) {
          final parsed = DateBet.tryParseLabel(l.label);
          if (parsed == null) continue;
          ctrl.addSingle(
            day: parsed.day,
            month: parsed.month,
            amount: l.amount,
          );
        }
      case GameType.multiSorteo:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final resolved = widget.game;
    if (resolved == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Juego')),
        body: _NotFound(gameId: widget.gameId),
      );
    }
    final child = switch (resolved.type) {
      GameType.date => _DateGameView(game: resolved),
      GameType.threeDigit => _Gana3GameView(game: resolved),
      GameType.fourDigit => _ComboGameView(game: resolved),
      GameType.multiSorteo => _MultiSorteoGameView(game: resolved),
      GameType.regular => _RegularGameView(game: resolved),
    };
    return GameLockGate(gameId: resolved.id, child: child);
  }
}

class _RegularGameView extends ConsumerWidget {
  const _RegularGameView({required this.game});

  final Game game;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cart = ref.watch(cartControllerProvider(game.id));
    final controller = ref.read(cartControllerProvider(game.id).notifier);
    final printerState = ref.watch(printerControllerProvider);
    final submitting = ref.watch(ticketSubmittingProvider);
    final formResetKey = ref.watch(formResetProvider(game.id));

    return Scaffold(
      appBar: AppBar(
        title: Text(game.name),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_circle_outline),
            tooltip: 'Registrar línea',
            onPressed: () => _openLineForm(context, controller),
          ),
          IconButton(
            icon: const Icon(Icons.casino_outlined),
            tooltip: 'Registrar aleatorio',
            onPressed: () => _openRandomForm(context, controller),
          ),
          IconButton(
            icon: const Icon(Icons.qr_code_scanner),
            tooltip: 'Escanear boleto',
            onPressed: () => context.push('/juegos/${game.id}/escanear', extra: game),
          ),
          IconButton(
            icon: const Icon(Icons.delete_sweep_outlined),
            tooltip: 'Limpiar carrito',
            onPressed: cart.isEmpty
                ? null
                : () => _confirmClear(context, controller.clear),
          ),
        ],
      ),
      body: Column(
        children: [
          SaleLimitsBannerAuto(gameId: game.id),
          QuickBetForm(
            key: ValueKey('quick-bet-form-$formResetKey'),
            onSubmit: controller.addSingle,
            onClientChanged: controller.setClient,
          ),
          Expanded(
            child: cart.isEmpty
                ? const _EmptyView()
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: cart.bets.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, i) => BetTile(
                      bet: cart.bets[i],
                      gameId: game.id,
                      onRemove: () => controller.removeAt(i),
                    ),
                  ),
          ),
          if (cart.isNotEmpty)
            _TotalBar(
              total: cart.total,
              numberCount: cart.count,
              isPrinting: printerState.isPrinting || submitting,
              onPrint: () => _printRegular(context, ref, game, cart),
            ),
        ],
      ),
    );
  }

  Future<void> _openLineForm(
    BuildContext context,
    CartController controller,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => LineForm(
        onSubmit: (r) {
          controller.addRange(
            start: r.start,
            end: r.end,
            amount: r.amount,
          );
          Navigator.of(ctx).pop();
        },
      ),
    );
  }

  Future<void> _openRandomForm(
    BuildContext context,
    CartController controller,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => RandomForm(
        onSubmit: (r) {
          controller.addRandom(count: r.count, amount: r.amount);
          Navigator.of(ctx).pop();
        },
      ),
    );
  }
}

class _DateGameView extends ConsumerWidget {
  const _DateGameView({required this.game});

  final Game game;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cart = ref.watch(dateCartControllerProvider(game.id));
    final controller =
        ref.read(dateCartControllerProvider(game.id).notifier);
    final printerState = ref.watch(printerControllerProvider);
    final submitting = ref.watch(ticketSubmittingProvider);
    final formResetKey = ref.watch(formResetProvider(game.id));

    return Scaffold(
      appBar: AppBar(
        title: Text(game.name),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_circle_outline),
            tooltip: 'Registrar línea',
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: true,
              builder: (ctx) => DateLineForm(
                onSubmit: (r) {
                  controller.addRange(
                    dayStart: r.dayStart,
                    dayEnd: r.dayEnd,
                    month: r.month,
                    amount: r.amount,
                  );
                  Navigator.of(ctx).pop();
                },
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.qr_code_scanner),
            tooltip: 'Escanear boleto',
            onPressed: () => context.push('/juegos/${game.id}/escanear', extra: game),
          ),
          IconButton(
            icon: const Icon(Icons.delete_sweep_outlined),
            tooltip: 'Limpiar carrito',
            onPressed: cart.isEmpty
                ? null
                : () => _confirmClear(context, controller.clear),
          ),
        ],
      ),
      body: Column(
        children: [
          SaleLimitsBannerAuto(gameId: game.id),
          QuickDateBetForm(
            key: ValueKey('quick-date-bet-form-$formResetKey'),
            onSubmit: controller.addSingle,
            onClientChanged: controller.setClient,
          ),
          Expanded(
            child: cart.isEmpty
                ? const _EmptyView(
                    icon: Icons.calendar_month_outlined,
                    label: 'Aún no hay fechas registradas',
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: cart.bets.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, i) => DateBetTile(
                      bet: cart.bets[i],
                      gameId: game.id,
                      onRemove: () => controller.removeAt(i),
                    ),
                  ),
          ),
          if (cart.isNotEmpty)
            _TotalBar(
              total: cart.total,
              numberCount: cart.count,
              isPrinting: printerState.isPrinting || submitting,
              onPrint: () => _printDates(context, ref, game, cart),
            ),
        ],
      ),
    );
  }
}

class _MultiSorteoGameView extends ConsumerStatefulWidget {
  const _MultiSorteoGameView({required this.game});

  final Game game;

  @override
  ConsumerState<_MultiSorteoGameView> createState() =>
      _MultiSorteoGameViewState();
}

class _MultiSorteoGameViewState
    extends ConsumerState<_MultiSorteoGameView> {
  Game? _selectedSubGame;
  final Set<DateTime> _selectedDrawAts = <DateTime>{};
  bool _isBatchPrinting = false;

  @override
  Widget build(BuildContext context) {
    final gamesAsync = ref.watch(gamesControllerProvider);
    final printerState = ref.watch(printerControllerProvider);
    final submitting = ref.watch(ticketSubmittingProvider);

    final subGames = (gamesAsync.value ?? const <Game>[])
        .where((g) => g.type != GameType.multiSorteo && g.id != widget.game.id)
        .toList();

    if (_selectedSubGame == null && subGames.isNotEmpty) {
      _selectedSubGame = subGames.first;
    } else if (_selectedSubGame != null &&
        !subGames.any((g) => g.id == _selectedSubGame!.id)) {
      _selectedSubGame = subGames.isNotEmpty ? subGames.first : null;
      _selectedDrawAts.clear();
    }

    final sub = _selectedSubGame;
    final cartSummary = sub == null ? null : _readCartSummary(sub);

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.game.name, style: const TextStyle(fontSize: 18)),
            if (sub != null)
              Text(sub.name, style: const TextStyle(fontSize: 12)),
          ],
        ),
        actions: [
          if (sub != null)
            IconButton(
              icon: const Icon(Icons.delete_sweep_outlined),
              tooltip: 'Limpiar carrito',
              onPressed: cartSummary != null && !cartSummary.isEmpty
                  ? () => _confirmClear(context, () => _clearCart(sub))
                  : null,
            ),
        ],
      ),
      body: Column(
        children: [
          _SubGameChips(
            subGames: subGames,
            selectedId: sub?.id,
            onSelected: (g) => setState(() {
              _selectedSubGame = g;
              _selectedDrawAts.clear();
            }),
          ),
          if (sub != null) ...[
            SaleLimitsBannerAuto(gameId: sub.id),
            _cartBodyFor(sub),
            _AvailableDrawsSelector(
              gameId: sub.id,
              selected: _selectedDrawAts,
              onToggle: (d) => setState(() {
                if (_selectedDrawAts.contains(d)) {
                  _selectedDrawAts.remove(d);
                } else {
                  _selectedDrawAts.add(d);
                }
              }),
            ),
            if (cartSummary != null &&
                !cartSummary.isEmpty &&
                _selectedDrawAts.isNotEmpty)
              _MultiTotalBar(
                total: cartSummary.total * _selectedDrawAts.length,
                ticketCount: _selectedDrawAts.length,
                isPrinting: _isBatchPrinting ||
                    printerState.isPrinting ||
                    submitting,
                onPrint: () => _printMultiSorteoDraws(sub),
              ),
          ],
        ],
      ),
    );
  }

  Widget _cartBodyFor(Game sub) {
    final formResetKey = ref.watch(formResetProvider(sub.id));
    switch (sub.type) {
      case GameType.regular:
        final cart = ref.watch(cartControllerProvider(sub.id));
        final controller = ref.read(cartControllerProvider(sub.id).notifier);
        return Expanded(
          child: _scrollableCart(
            form: QuickBetForm(
              key: ValueKey('quick-bet-form-$formResetKey'),
              onSubmit: controller.addSingle,
              onClientChanged: controller.setClient,
            ),
            isEmpty: cart.isEmpty,
            itemCount: cart.bets.length,
            itemBuilder: (i) => BetTile(
              bet: cart.bets[i],
              gameId: sub.id,
              onRemove: () => controller.removeAt(i),
            ),
          ),
        );
      case GameType.date:
        final cart = ref.watch(dateCartControllerProvider(sub.id));
        final controller =
            ref.read(dateCartControllerProvider(sub.id).notifier);
        return Expanded(
          child: _scrollableCart(
            form: QuickDateBetForm(
              key: ValueKey('quick-date-bet-form-$formResetKey'),
              onSubmit: controller.addSingle,
              onClientChanged: controller.setClient,
            ),
            isEmpty: cart.isEmpty,
            emptyIcon: Icons.calendar_month_outlined,
            emptyLabel: 'Aún no hay fechas registradas',
            itemCount: cart.bets.length,
            itemBuilder: (i) => DateBetTile(
              bet: cart.bets[i],
              gameId: sub.id,
              onRemove: () => controller.removeAt(i),
            ),
          ),
        );
      case GameType.threeDigit:
        final cart = ref.watch(gana3CartControllerProvider(sub.id));
        final controller =
            ref.read(gana3CartControllerProvider(sub.id).notifier);
        return Expanded(
          child: _scrollableCart(
            form: QuickGana3BetForm(
              key: ValueKey('quick-gana3-bet-form-$formResetKey'),
              onSubmit: controller.addSingle,
              onClientChanged: controller.setClient,
            ),
            isEmpty: cart.isEmpty,
            itemCount: cart.bets.length,
            itemBuilder: (i) => Gana3BetTile(
              bet: cart.bets[i],
              gameId: sub.id,
              onRemove: () => controller.removeAt(i),
            ),
          ),
        );
      case GameType.fourDigit:
        final subMultiplier = ref.watch(effectiveGamePrizeForGameProvider(sub.id))?.exactMultiplier ?? sub.exactMultiplier ?? kComboMultiplier;
        final cart = ref.watch(comboCartControllerProvider((sub.id, subMultiplier)));
        final controller =
            ref.read(comboCartControllerProvider((sub.id, subMultiplier)).notifier);
        return Expanded(
          child: _scrollableCart(
            form: QuickComboBetForm(
              key: ValueKey('quick-combo-bet-form-$formResetKey'),
              onSubmit: controller.addSingle,
              onClientChanged: controller.setClient,
            ),
            isEmpty: cart.isEmpty,
            itemCount: cart.bets.length,
            itemBuilder: (i) => ComboBetTile(
              bet: cart.bets[i],
              gameId: sub.id,
              onRemove: () => controller.removeAt(i),
            ),
          ),
        );
      case GameType.multiSorteo:
        return const SizedBox.shrink();
    }
  }

  Widget _scrollableCart({
    required Widget form,
    required bool isEmpty,
    required int itemCount,
    required Widget Function(int index) itemBuilder,
    IconData emptyIcon = Icons.list_alt_outlined,
    String emptyLabel = 'Aún no hay números registrados',
  }) {
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(child: form),
        if (isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: _EmptyView(icon: emptyIcon, label: emptyLabel),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            sliver: SliverList.separated(
              itemCount: itemCount,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (_, i) => itemBuilder(i),
            ),
          ),
      ],
    );
  }

  ({int total, int count, bool isEmpty}) _readCartSummary(Game sub) {
    switch (sub.type) {
      case GameType.regular:
        final c = ref.watch(cartControllerProvider(sub.id));
        return (total: c.total, count: c.count, isEmpty: c.isEmpty);
      case GameType.date:
        final c = ref.watch(dateCartControllerProvider(sub.id));
        return (total: c.total, count: c.count, isEmpty: c.isEmpty);
      case GameType.threeDigit:
        final c = ref.watch(gana3CartControllerProvider(sub.id));
        return (total: c.total, count: c.count, isEmpty: c.isEmpty);
      case GameType.fourDigit:
        final sumMultiplier = ref.watch(effectiveGamePrizeForGameProvider(sub.id))?.exactMultiplier ?? sub.exactMultiplier ?? kComboMultiplier;
        final c = ref.watch(comboCartControllerProvider((sub.id, sumMultiplier)));
        return (total: c.total, count: c.count, isEmpty: c.isEmpty);
      case GameType.multiSorteo:
        return (total: 0, count: 0, isEmpty: true);
    }
  }

  void _clearCart(Game sub) {
    switch (sub.type) {
      case GameType.regular:
        ref.read(cartControllerProvider(sub.id).notifier).clear();
      case GameType.date:
        ref.read(dateCartControllerProvider(sub.id).notifier).clear();
      case GameType.threeDigit:
        ref.read(gana3CartControllerProvider(sub.id).notifier).clear();
      case GameType.fourDigit:
        final clrMultiplier = ref.read(effectiveGamePrizeForGameProvider(sub.id))?.exactMultiplier ?? sub.exactMultiplier ?? kComboMultiplier;
        ref.read(comboCartControllerProvider((sub.id, clrMultiplier)).notifier).clear();
      case GameType.multiSorteo:
        return;
    }
  }

  Future<void> _printMultiSorteoDraws(Game sub) async {
    if (_isBatchPrinting) return;
    setState(() => _isBatchPrinting = true);
    try {
      final draws = _selectedDrawAts.toList()..sort();
      final messenger = ScaffoldMessenger.of(context);
      var okCount = 0;
      for (final drawAt in draws) {
        final ok = await _printOneForDraw(sub, drawAt);
        if (!ok) {
          messenger.showSnackBar(SnackBar(
            content: Text(
              'Se generaron $okCount de ${draws.length} tickets. '
              'Revisa el error del último intento.',
            ),
          ));
          return;
        }
        okCount++;
      }
      if (!mounted) return;
      _clearCart(sub);
      // Fuerza a los forms del subgame a recrearse desde cero — sino el
      // TextField "Cliente" mantiene el nombre para la siguiente venta.
      ref.read(formResetProvider(sub.id).notifier).bump();
      _selectedDrawAts.clear();
      ref.invalidate(availableDrawsProvider(sub.id));
      messenger.showSnackBar(SnackBar(
        content: Text('$okCount ticket(s) impreso(s) correctamente'),
      ));
    } finally {
      if (mounted) setState(() => _isBatchPrinting = false);
    }
  }

  Future<bool> _printOneForDraw(Game sub, DateTime drawAt) async {
    switch (sub.type) {
      case GameType.regular:
        final cart = ref.read(cartControllerProvider(sub.id));
        return _persistAndPrintForSub(
          sub: sub,
          client: cart.client,
          drawAt: drawAt,
          lines: cart.bets
              .map((b) => (
                    label: b.numberLabel,
                    amount: b.amount,
                    prize: b.prize,
                    subGameId: null as String?,
                    subGameName: null as String?,
                  ))
              .toList(),
          buildPayload: (receipt) => TicketPayload(
            id: receipt.id,
            gameId: sub.id,
            gameSlug: sub.slug,
            gameName: sub.name,
            lines: cart.bets
                .map((b) => TicketLine(
                      number: b.numberLabel,
                      amount: b.amount,
                      prize: b.prize,
                    ))
                .toList(),
            folio: receipt.folio,
            date: receipt.createdAt,
            drawAt: receipt.drawAt,
            seller: ref.read(currentUserProvider)?.name,
            client: cart.client,
            salePoint: ref.read(activeSalePointProvider).selected?.name,
          ),
        );
      case GameType.date:
        final cart = ref.read(dateCartControllerProvider(sub.id));
        return _persistAndPrintForSub(
          sub: sub,
          client: cart.client,
          drawAt: drawAt,
          lines: cart.bets
              .map((b) => (
                    label: b.label,
                    amount: b.amount,
                    prize: b.prize,
                    subGameId: null as String?,
                    subGameName: null as String?,
                  ))
              .toList(),
          buildPayload: (receipt) => TicketPayload(
            id: receipt.id,
            gameId: sub.id,
            gameSlug: sub.slug,
            gameName: sub.name,
            lines: cart.bets
                .map((b) => TicketLine(
                      number: b.label,
                      amount: b.amount,
                      prize: b.prize,
                    ))
                .toList(),
            folio: receipt.folio,
            date: receipt.createdAt,
            drawAt: receipt.drawAt,
            seller: ref.read(currentUserProvider)?.name,
            client: cart.client,
            salePoint: ref.read(activeSalePointProvider).selected?.name,
            isDate: true,
          ),
        );
      case GameType.threeDigit:
        final cart = ref.read(gana3CartControllerProvider(sub.id));
        return _persistAndPrintForSub(
          sub: sub,
          client: cart.client,
          drawAt: drawAt,
          lines: cart.bets
              .map((b) => (
                    label: b.isExact ? b.numberLabel : '${b.numberLabel} (F)',
                    amount: b.amount,
                    prize: b.prize,
                    subGameId: null as String?,
                    subGameName: null as String?,
                  ))
              .toList(),
          buildPayload: (receipt) => TicketPayload(
            id: receipt.id,
            gameId: sub.id,
            gameSlug: sub.slug,
            gameName: sub.name,
            lines: cart.bets
                .map((b) => TicketLine(
                      number: b.isExact
                          ? b.numberLabel
                          : '${b.numberLabel} (F)',
                      amount: b.amount,
                      prize: b.prize,
                    ))
                .toList(),
            folio: receipt.folio,
            date: receipt.createdAt,
            drawAt: receipt.drawAt,
            seller: ref.read(currentUserProvider)?.name,
            client: cart.client,
            salePoint: ref.read(activeSalePointProvider).selected?.name,
          ),
        );
      case GameType.fourDigit:
        final printMultiplier = ref.read(effectiveGamePrizeForGameProvider(sub.id))?.exactMultiplier ?? sub.exactMultiplier ?? kComboMultiplier;
        final cart = ref.read(comboCartControllerProvider((sub.id, printMultiplier)));
        return _persistAndPrintForSub(
          sub: sub,
          client: cart.client,
          drawAt: drawAt,
          lines: cart.bets
              .map((b) => (
                    label: b.numberLabel,
                    amount: b.amount,
                    prize: b.prize,
                    subGameId: null as String?,
                    subGameName: null as String?,
                  ))
              .toList(),
          buildPayload: (receipt) => TicketPayload(
            id: receipt.id,
            gameId: sub.id,
            gameSlug: sub.slug,
            gameName: sub.name,
            lines: cart.bets
                .map((b) => TicketLine(
                      number: b.numberLabel,
                      amount: b.amount,
                      prize: b.prize,
                    ))
                .toList(),
            folio: receipt.folio,
            date: receipt.createdAt,
            drawAt: receipt.drawAt,
            seller: ref.read(currentUserProvider)?.name,
            client: cart.client,
            salePoint: ref.read(activeSalePointProvider).selected?.name,
            isFourDigit: true,
          ),
        );
      case GameType.multiSorteo:
        return false;
    }
  }

  Future<bool> _persistAndPrintForSub({
    required Game sub,
    required String? client,
    required DateTime drawAt,
    required List<_RequestLine> lines,
    required TicketPayload Function(TicketReceipt) buildPayload,
  }) async {
    var ok = false;
    await _persistAndPrint(
      context,
      ref,
      game: sub,
      client: client,
      lines: lines,
      buildPayload: buildPayload,
      drawAt: drawAt,
      skipLockCheck: true,
      onSuccess: () => ok = true,
    );
    return ok;
  }
}

class _SubGameChips extends StatelessWidget {
  const _SubGameChips({
    required this.subGames,
    required this.selectedId,
    required this.onSelected,
  });

  final List<Game> subGames;
  final String? selectedId;
  final ValueChanged<Game> onSelected;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      child: SizedBox(
        height: 40,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: subGames.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (_, i) {
            final g = subGames[i];
            return ChoiceChip(
              label: Text(g.name),
              selected: selectedId == g.id,
              onSelected: (_) => onSelected(g),
            );
          },
        ),
      ),
    );
  }
}

class _AvailableDrawsSelector extends ConsumerWidget {
  const _AvailableDrawsSelector({
    required this.gameId,
    required this.selected,
    required this.onToggle,
  });

  final String gameId;
  final Set<DateTime> selected;
  final ValueChanged<DateTime> onToggle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final draws = ref.watch(availableDrawsProvider(gameId));
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: Colors.black.withValues(alpha: 0.08)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Sorteos disponibles',
            style: Theme.of(context)
                .textTheme
                .titleSmall
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          draws.when(
            loading: () =>
                const SizedBox(height: 32, child: LinearProgressIndicator()),
            error: (e, _) => Text(
              'No se pudieron cargar los sorteos.',
              style: TextStyle(color: Colors.red.shade700),
            ),
            data: (items) {
              if (items.isEmpty) {
                return const Text(
                  'No hay sorteos disponibles hoy.',
                );
              }
              return ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 110),
                child: SingleChildScrollView(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: items
                        .map((d) => FilterChip(
                              label: Text(formatTime12h(d.drawAt)),
                              selected: selected.contains(d.drawAt),
                              onSelected: (_) => onToggle(d.drawAt),
                            ))
                        .toList(),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _MultiTotalBar extends ConsumerWidget {
  const _MultiTotalBar({
    required this.total,
    required this.ticketCount,
    required this.isPrinting,
    required this.onPrint,
  });

  final int total;
  final int ticketCount;
  final bool isPrinting;
  final VoidCallback onPrint;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final method = ref.watch(settingsControllerProvider).value ??
        BillingMethod.bluetoothPrinter;
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          border: Border(
            top: BorderSide(color: Colors.black.withValues(alpha: 0.08)),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    kCurrencyFormat.format(total),
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  Text(
                    '$ticketCount ticket${ticketCount == 1 ? '' : 's'}',
                    style: const TextStyle(color: Colors.black54),
                  ),
                ],
              ),
            ),
            FilledButton.icon(
              icon: isPrinting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Icon(_iconFor(method)),
              label: Text('${method.actionLabel} $ticketCount'),
              onPressed: isPrinting ? null : onPrint,
            ),
          ],
        ),
      ),
    );
  }
}

/// Icono para el botón según el método de facturación activo. Se comparte
/// entre `_TotalBar` y `_MultiTotalBar`.
IconData _iconFor(BillingMethod method) => switch (method) {
      BillingMethod.bluetoothPrinter => Icons.print,
      BillingMethod.whatsapp => Icons.share,
    };


class _ComboGameView extends ConsumerWidget {
  const _ComboGameView({required this.game});

  final Game game;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final comboMultiplier = ref.watch(effectiveGamePrizeForGameProvider(game.id))?.exactMultiplier ?? game.exactMultiplier ?? kComboMultiplier;
    final cart = ref.watch(comboCartControllerProvider((game.id, comboMultiplier)));
    final controller =
        ref.read(comboCartControllerProvider((game.id, comboMultiplier)).notifier);
    final printerState = ref.watch(printerControllerProvider);
    final submitting = ref.watch(ticketSubmittingProvider);
    final formResetKey = ref.watch(formResetProvider(game.id));

    return Scaffold(
      appBar: AppBar(
        title: Text(game.name),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_circle_outline),
            tooltip: 'Registrar línea',
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: true,
              builder: (ctx) => ComboLineForm(
                onSubmit: (r) {
                  controller.addRange(
                    start: r.start,
                    end: r.end,
                    amount: r.amount,
                  );
                  Navigator.of(ctx).pop();
                },
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.casino_outlined),
            tooltip: 'Registrar aleatorio',
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: true,
              builder: (ctx) => ComboRandomForm(
                onSubmit: (r) {
                  controller.addRandom(count: r.count, amount: r.amount);
                  Navigator.of(ctx).pop();
                },
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.qr_code_scanner),
            tooltip: 'Escanear boleto',
            onPressed: () => context.push('/juegos/${game.id}/escanear', extra: game),
          ),
          IconButton(
            icon: const Icon(Icons.delete_sweep_outlined),
            tooltip: 'Limpiar carrito',
            onPressed: cart.isEmpty
                ? null
                : () => _confirmClear(context, controller.clear),
          ),
        ],
      ),
      body: Column(
        children: [
          SaleLimitsBannerAuto(gameId: game.id),
          QuickComboBetForm(
            key: ValueKey('quick-combo-bet-form-$formResetKey'),
            onSubmit: controller.addSingle,
            onClientChanged: controller.setClient,
          ),
          Expanded(
            child: cart.isEmpty
                ? const _EmptyView(
                    icon: Icons.tag,
                    label: 'Aún no hay números registrados',
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: cart.bets.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, i) => ComboBetTile(
                      bet: cart.bets[i],
                      gameId: game.id,
                      onRemove: () => controller.removeAt(i),
                    ),
                  ),
          ),
          if (cart.isNotEmpty)
            _TotalBar(
              total: cart.total,
              numberCount: cart.count,
              isPrinting: printerState.isPrinting || submitting,
              onPrint: () => _printCombo(context, ref, game, cart),
            ),
        ],
      ),
    );
  }
}

class _Gana3GameView extends ConsumerWidget {
  const _Gana3GameView({required this.game});

  final Game game;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cart = ref.watch(gana3CartControllerProvider(game.id));
    final controller =
        ref.read(gana3CartControllerProvider(game.id).notifier);
    final printerState = ref.watch(printerControllerProvider);
    final submitting = ref.watch(ticketSubmittingProvider);
    final formResetKey = ref.watch(formResetProvider(game.id));

    return Scaffold(
      appBar: AppBar(
        title: Text(game.name),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_circle_outline),
            tooltip: 'Registrar línea',
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: true,
              builder: (ctx) => Gana3LineForm(
                onSubmit: (r) {
                  controller.addRange(
                    start: r.start,
                    end: r.end,
                    amount: r.amount,
                    isExact: r.isExact,
                  );
                  Navigator.of(ctx).pop();
                },
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.casino_outlined),
            tooltip: 'Registrar aleatorio',
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: true,
              builder: (ctx) => Gana3RandomForm(
                onSubmit: (r) {
                  controller.addRandom(
                    count: r.count,
                    amount: r.amount,
                    isExact: r.isExact,
                  );
                  Navigator.of(ctx).pop();
                },
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.qr_code_scanner),
            tooltip: 'Escanear boleto',
            onPressed: () => context.push('/juegos/${game.id}/escanear', extra: game),
          ),
          IconButton(
            icon: const Icon(Icons.delete_sweep_outlined),
            tooltip: 'Limpiar carrito',
            onPressed: cart.isEmpty
                ? null
                : () => _confirmClear(context, controller.clear),
          ),
        ],
      ),
      body: Column(
        children: [
          SaleLimitsBannerAuto(gameId: game.id),
          QuickGana3BetForm(
            key: ValueKey('quick-gana3-bet-form-$formResetKey'),
            onSubmit: controller.addSingle,
            onClientChanged: controller.setClient,
          ),
          Expanded(
            child: cart.isEmpty
                ? const _EmptyView(
                    icon: Icons.tag,
                    label: 'Aún no hay números registrados',
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: cart.bets.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, i) => Gana3BetTile(
                      bet: cart.bets[i],
                      gameId: game.id,
                      onRemove: () => controller.removeAt(i),
                    ),
                  ),
          ),
          if (cart.isNotEmpty)
            _TotalBar(
              total: cart.total,
              numberCount: cart.count,
              isPrinting: printerState.isPrinting || submitting,
              onPrint: () => _printGana3(context, ref, game, cart),
            ),
        ],
      ),
    );
  }
}

Future<void> _confirmClear(
  BuildContext context,
  VoidCallback onConfirm,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (_) => AlertDialog(
      title: const Text('Limpiar carrito'),
      content: const Text('¿Descartar todos los números registrados?'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Limpiar'),
        ),
      ],
    ),
  );
  if (confirmed ?? false) onConfirm();
}

Future<void> _printRegular(
  BuildContext context,
  WidgetRef ref,
  Game game,
  CartState cart,
) async {
  final lines = cart.bets
      .map((b) => (
            label: b.numberLabel,
            amount: b.amount,
            prize: b.prize,
            subGameId: null as String?,
            subGameName: null as String?,
          ))
      .toList();

  await _persistAndPrint(
    context,
    ref,
    game: game,
    client: cart.client,
    lines: lines,
    buildPayload: (receipt) => TicketPayload(
      id: receipt.id,
      gameId: game.id,
      gameSlug: game.slug,
      gameName: game.name,
      lines: cart.bets
          .map((b) => TicketLine(
                number: b.numberLabel,
                amount: b.amount,
                prize: b.prize,
              ))
          .toList(),
      folio: receipt.folio,
      date: receipt.createdAt,
      drawAt: receipt.drawAt,
      seller: ref.read(currentUserProvider)?.name,
      client: cart.client,
      salePoint: ref.read(activeSalePointProvider).selected?.name,
    ),
    onSuccess: () {
      ref.read(cartControllerProvider(game.id).notifier).clear();
      // Fuerza a los forms a recrearse desde cero → limpia el
      // `TextEditingController` local del campo "Cliente" que sino
      // conserva el nombre para la siguiente venta.
      ref.read(formResetProvider(game.id).notifier).bump();
    },
  );
}

Future<void> _printCombo(
  BuildContext context,
  WidgetRef ref,
  Game game,
  ComboCartState cart,
) async {
  final lines = cart.bets
      .map((b) => (
            label: b.numberLabel,
            amount: b.amount,
            prize: b.prize,
            subGameId: null as String?,
            subGameName: null as String?,
          ))
      .toList();

  await _persistAndPrint(
    context,
    ref,
    game: game,
    client: cart.client,
    lines: lines,
    buildPayload: (receipt) => TicketPayload(
      id: receipt.id,
      gameId: game.id,
      gameSlug: game.slug,
      gameName: game.name,
      lines: cart.bets
          .map((b) => TicketLine(
                number: b.numberLabel,
                amount: b.amount,
                prize: b.prize,
              ))
          .toList(),
      folio: receipt.folio,
      date: receipt.createdAt,
      drawAt: receipt.drawAt,
      seller: ref.read(currentUserProvider)?.name,
      client: cart.client,
      salePoint: ref.read(activeSalePointProvider).selected?.name,
      isFourDigit: true,
    ),
    onSuccess: () {
      // Tiene que coincidir con la clave de familia con la que se creó
      // el carrito, si no se limpia otro y el real queda cargado.
      final successMultiplier = cart.bets.isNotEmpty
          ? cart.bets.first.multiplier
          : (game.exactMultiplier ?? kComboMultiplier);
      ref.read(comboCartControllerProvider((game.id, successMultiplier)).notifier).clear();
      ref.read(formResetProvider(game.id).notifier).bump();
    },
  );
}

Future<void> _printGana3(
  BuildContext context,
  WidgetRef ref,
  Game game,
  Gana3CartState cart,
) async {
  final lines = cart.bets
      .map((b) => (
            label: b.isExact ? b.numberLabel : '${b.numberLabel} (F)',
            amount: b.amount,
            prize: b.prize,
            subGameId: null as String?,
            subGameName: null as String?,
          ))
      .toList();

  await _persistAndPrint(
    context,
    ref,
    game: game,
    client: cart.client,
    lines: lines,
    buildPayload: (receipt) => TicketPayload(
      id: receipt.id,
      gameId: game.id,
      gameSlug: game.slug,
      gameName: game.name,
      lines: cart.bets
          .map((b) => TicketLine(
                number: b.isExact ? b.numberLabel : '${b.numberLabel} (F)',
                amount: b.amount,
                prize: b.prize,
              ))
          .toList(),
      folio: receipt.folio,
      date: receipt.createdAt,
      drawAt: receipt.drawAt,
      seller: ref.read(currentUserProvider)?.name,
      client: cart.client,
      salePoint: ref.read(activeSalePointProvider).selected?.name,
    ),
    onSuccess: () {
      ref.read(gana3CartControllerProvider(game.id).notifier).clear();
      ref.read(formResetProvider(game.id).notifier).bump();
    },
  );
}

Future<void> _printDates(
  BuildContext context,
  WidgetRef ref,
  Game game,
  DateCartState cart,
) async {
  final lines = cart.bets
      .map((b) => (
            label: b.label,
            amount: b.amount,
            prize: b.prize,
            subGameId: null as String?,
            subGameName: null as String?,
          ))
      .toList();

  await _persistAndPrint(
    context,
    ref,
    game: game,
    client: cart.client,
    lines: lines,
    buildPayload: (receipt) => TicketPayload(
      id: receipt.id,
      gameId: game.id,
      gameSlug: game.slug,
      gameName: game.name,
      lines: cart.bets
          .map((b) => TicketLine(
                number: b.label,
                amount: b.amount,
                prize: b.prize,
              ))
          .toList(),
      folio: receipt.folio,
      date: receipt.createdAt,
      drawAt: receipt.drawAt,
      seller: ref.read(currentUserProvider)?.name,
      client: cart.client,
      salePoint: ref.read(activeSalePointProvider).selected?.name,
      isDate: true,
    ),
    onSuccess: () {
      ref.read(dateCartControllerProvider(game.id).notifier).clear();
      ref.read(formResetProvider(game.id).notifier).bump();
    },
  );
}

typedef _RequestLine = ({
  String label,
  int amount,
  int prize,
  String? subGameId,
  String? subGameName,
});

Future<void> _persistAndPrint(
  BuildContext context,
  WidgetRef ref, {
  required Game game,
  required String? client,
  required List<_RequestLine> lines,
  required TicketPayload Function(TicketReceipt) buildPayload,
  required VoidCallback onSuccess,
  DateTime? drawAt,
  bool skipLockCheck = false,
}) async {
  // Guard duro primero: bool sincrónico a nivel de módulo. Atrapa el
  // reentry aunque el rebuild del provider aún no haya llegado al widget.
  if (_submissionInFlight) return;
  _submissionInFlight = true;

  // Capturamos el notifier ANTES de empezar, y no volvemos a tocar `ref`
  // después del await.
  //
  // `ticketSubmittingProvider` no es autoDispose, así que el notifier
  // sobrevive aunque la pantalla se desmonte; el WidgetRef no. Si el
  // vendedor se cansa de esperar y toca "atrás" en medio de la venta, un
  // `ref.read()` en el finally lanza y el flag de "vendiendo" queda en
  // true PARA TODA LA APP: a partir de ahí el botón Imprimir de cualquier
  // juego aparece deshabilitado y girando hasta reiniciar.
  final submitting = ref.read(ticketSubmittingProvider.notifier);
  submitting.setValue(true);
  try {
    await _persistAndPrintInner(
      context,
      ref,
      game: game,
      client: client,
      lines: lines,
      buildPayload: buildPayload,
      onSuccess: onSuccess,
      drawAt: drawAt,
      skipLockCheck: skipLockCheck,
    );
  } finally {
    _submissionInFlight = false;
    submitting.setValue(false);
    final fp = _inFlightFingerprint;
    if (fp != null && !_keepInFlightFingerprint) {
      _pendingRequestIdByFingerprint.remove(fp);
    }
    _inFlightFingerprint = null;
    _keepInFlightFingerprint = false;
  }
}

Future<void> _persistAndPrintInner(
  BuildContext context,
  WidgetRef ref, {
  required Game game,
  required String? client,
  required List<_RequestLine> lines,
  required TicketPayload Function(TicketReceipt) buildPayload,
  required VoidCallback onSuccess,
  DateTime? drawAt,
  bool skipLockCheck = false,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final salePoint = ref.read(activeSalePointProvider).selected;
  final lock = ref.read(gameLockControllerProvider(game.id));
  final billingMethod =
      ref.read(settingsControllerProvider).value ?? BillingMethod.bluetoothPrinter;

  if (!skipLockCheck && lock.isLocked) {
    messenger.showSnackBar(const SnackBar(
      content: Text('Sorteo en curso. No se pueden ingresar boletos ahora.'),
    ));
    return;
  }
  if (salePoint == null) {
    messenger.showSnackBar(const SnackBar(
      content: Text('No hay puesto de venta activo.'),
    ));
    return;
  }
  // Intenta verificar/reconectar la impresora antes de imprimir para evitar
  // bytes buffereados en un socket muerto ("ticket fantasma"). Si no hay
  // impresora disponible la venta igual procede — se notifica al final.
  bool printerReady = false;
  if (billingMethod == BillingMethod.bluetoothPrinter) {
    printerReady = await ref
        .read(printerControllerProvider.notifier)
        .verifyConnectedOrReconnect();
  }

  final resolvedDrawAt = drawAt ?? lock.nextDrawAt;

  // Las tres consultas previas a la venta no dependen una de otra, así que
  // se disparan juntas y se esperan después. En serie eran tres viajes al
  // servidor encadenados con el botón Imprimir ya girando; en paralelo el
  // costo es el de la más lenta.
  //
  // Cada una absorbe su propio error para que, si la primera que
  // esperamos falla, las otras no queden como futures huérfanos con
  // excepción sin capturar.
  final prizesFuture =
      ref.read(effectiveGamePrizesProvider(salePoint.id).future);
  final minAmountsFuture = getIt<SaleLimitsRepository>()
      .getMinAmountsByNumber(gameId: game.id, salePointId: salePoint.id)
      .then((r) => r.fold((_) => <String, int>{}, (m) => m))
      .catchError((_) => <String, int>{});
  final maxPerTicketFuture = resolvedDrawAt == null
      ? Future<int?>.value()
      : getIt<SaleLimitsRepository>()
          .getAvailability(
            SaleLimitAvailabilityQuery(
              gameId: game.id,
              salePointId: salePoint.id,
              drawAt: resolvedDrawAt,
            ),
          )
          .then<int?>((r) => r.fold((_) => null, (a) => a.maxPerTicket))
          .catchError((_) => null);

  // Rescale line prizes if this sucursal has per-game overrides. We look
  // up the effective multipliers, then for each line detect whether the
  // caller used the "main" or "secondary" default and swap it for the
  // override. Custom prizes matching neither default pass through unchanged.
  final prizesAsync = await prizesFuture;
  final prizeByGameId = <String, EffectiveGamePrize>{
    for (final p in prizesAsync) p.gameId: p,
  };

  final requestLines = lines.map((l) {
    // A ticket line's game_id is the parent game unless it's a sub-game
    // line (multi-sorteo). Use whichever applies for the multiplier lookup.
    final gameIdForLookup = l.subGameId ?? game.id;
    final override = prizeByGameId[gameIdForLookup];
    final prize =
        rescaleEffectivePrize(l.amount, l.prize, override, label: l.label);
    final pairEasyPrize = _resolvePairEasyPrize(l, override);
    return CreateTicketLine(
      label: l.label,
      amount: l.amount,
      prize: prize,
      pairEasyPrize: pairEasyPrize,
      subGameId: l.subGameId,
      subGameName: l.subGameName,
    );
  }).toList();

  // Monto mínimo por número. OJO: el backend NO valida esto — create-ticket
  // solo aplica `enforceSaleLimit` (tope por número y cuotas por vendedor).
  // Esta pantalla es el único lugar donde el mínimo se hace cumplir.
  final minAmounts = await minAmountsFuture;
  for (final line in requestLines) {
    final min = minAmounts[line.label];
    if (min != null && line.amount < min) {
      messenger.showSnackBar(SnackBar(
        content: Text(
          'Monto mínimo para "${line.label}" es C\$$min. Ingresaste C\$${line.amount}.',
        ),
      ));
      return;
    }
  }

  // Validate per-ticket maximum: each line must not exceed maxPerTicket.
  // Mismo caso que el mínimo de arriba: el backend no lo valida, esta es
  // la única barrera.
  if (resolvedDrawAt != null) {
    final maxPerTicket = await maxPerTicketFuture;
    if (maxPerTicket != null) {
      for (final line in requestLines) {
        if (line.amount > maxPerTicket) {
          final needed = (line.amount / maxPerTicket).ceil();
          messenger.showSnackBar(SnackBar(
            content: Text(
              'Máximo C\$$maxPerTicket por boleto para el número "${line.label}". '
              'Divide en $needed boletos de C\$$maxPerTicket.',
            ),
            duration: const Duration(seconds: 5),
          ));
          return;
        }
      }
    }
  }

  // UUID de idempotencia — combina:
  //   (a) Auto-retry del AuthInterceptor tras 401: el request queda con
  //       el mismo UUID → backend dedupea.
  //   (b) Retry manual del vendedor tras un error (impresión falló,
  //       timeout de red, etc.): el CACHE `_pendingRequestIdByFingerprint`
  //       hace que el mismo carrito (mismos números, mismo sorteo) reuse
  //       el UUID cacheado del intento anterior → backend dedupea → NO
  //       hay boleto duplicado en el registro contable aunque el vendedor
  //       toque "Imprimir" varias veces.
  // El cache se limpia solo cuando la venta se completa exitosamente
  // (después de `onSuccess()`), así la próxima venta con los mismos
  // números es una venta nueva de un potencial cliente distinto.
  final fingerprint = _cartFingerprint(
    gameId: game.id,
    salePointId: salePoint.id,
    drawAt: resolvedDrawAt,
    lines: lines,
    client: client,
  );
  // Solo se reutiliza una huella VIGENTE. Una entrada vencida pertenece a
  // un intento viejo y reusarla convertiría una venta nueva en una
  // reimpresión del boleto anterior.
  final cached = _pendingRequestIdByFingerprint[fingerprint];
  final now = DateTime.now();
  final isFresh =
      cached != null && now.difference(cached.at) < _kPendingRequestTtl;
  final clientRequestId = isFresh ? cached.id : _uuid.v4();
  _pendingRequestIdByFingerprint[fingerprint] =
      _PendingRequest(clientRequestId, isFresh ? cached.at : now);

  // A partir de acá la limpieza la garantiza el `finally` de
  // `_persistAndPrint`, pase lo que pase.
  _inFlightFingerprint = fingerprint;
  _keepInFlightFingerprint = false;

  final request = CreateTicketRequest(
    gameId: game.id,
    salePointId: salePoint.id,
    client: client,
    drawAt: resolvedDrawAt,
    lines: requestLines,
    clientRequestId: clientRequestId,
  );

  final result = await getIt<CreateTicket>().call(request);
  final receipt = result.fold<TicketReceipt?>(
    (failure) {
      messenger.showSnackBar(SnackBar(
        content: Text('No se pudo registrar el ticket: ${failure.message}'),
      ));
      return null;
    },
    (r) => r,
  );
  if (receipt == null) {
    // No sabemos si el boleto se creó (timeout, red caída): el reintento
    // debe mandar el MISMO id para que el backend dedupe.
    _keepInFlightFingerprint = true;
    return;
  }

  // Fresh sale — invalidate availability so the banner reflects the new
  // usage on next fetch. Family-level invalidation covers every (game,
  // sucursal, drawAt) combo cached, which is safest across pickers.
  ref.invalidate(saleLimitAvailabilityProvider);

  // ¿El backend creó un boleto NUEVO o devolvió uno que ya existía por
  // idempotencia? Son indistinguibles en la respuesta, salvo por la edad
  // del boleto: uno recién creado tiene segundos de vida. Avisar es
  // crítico — el vendedor debe saber que ese papel NO es una venta nueva
  // antes de cobrarle de nuevo al cliente.
  final ticketAge = DateTime.now().toUtc().difference(receipt.createdAt.toUtc());
  final isPreexistingTicket = ticketAge > _kPendingRequestTtl;
  if (isPreexistingTicket) {
    messenger.showSnackBar(SnackBar(
      backgroundColor: Colors.orange.shade800,
      duration: const Duration(seconds: 8),
      content: Text(
        'ATENCIÓN: esta jugada ya estaba registrada (boleto '
        '#${receipt.folio}). Se reimprimió el boleto original — NO es una '
        'venta nueva y NO se debe cobrar de nuevo.',
      ),
    ));
  }

  final payload = buildPayload(receipt);

  // Bifurcación por método de facturación. El ticket YA quedó persistido
  // en el backend arriba — a este punto solo cambia cómo se lo entregamos
  // al cliente. El UUID de idempotencia previene duplicados en retries.
  switch (billingMethod) {
    case BillingMethod.bluetoothPrinter:
      if (printerReady) {
        await ref.read(printerControllerProvider.notifier).printTicket(payload);
        final after = ref.read(printerControllerProvider);
        if (after.errorMessage != null) {
          messenger.showSnackBar(SnackBar(
            content: Text('Ticket #${receipt.folio} registrado, pero falló la '
                'impresión: ${after.errorMessage}'),
          ));
          return;
        }
      }
    case BillingMethod.whatsapp:
      if (!context.mounted) return;
      final shared = await const TicketImageShareService()
          .share(context: context, payload: payload);
      if (!context.mounted) return;
      if (!shared) {
        messenger.showSnackBar(SnackBar(
          content: Text('Ticket #${receipt.folio} registrado, pero falló la '
              'generación de la imagen para compartir.'),
        ));
        return;
      }
  }

  // Venta completada 100% (backend registrado + entregado). Liberamos
  // el UUID cacheado: la próxima venta con los mismos números será un
  // ticket nuevo (potencialmente otro cliente comprando lo mismo).
  _pendingRequestIdByFingerprint.remove(fingerprint);

  onSuccess();
  final drawTime = formatTime12h(receipt.drawAt);
  final noPrinter = !printerReady && billingMethod == BillingMethod.bluetoothPrinter;
  messenger.showSnackBar(SnackBar(
    content: Text(noPrinter
        ? 'Ticket #${receipt.folio} — Sorteo $drawTime. Sin impresora.'
        : 'Ticket #${receipt.folio} — Sorteo $drawTime'),
    duration: noPrinter ? const Duration(seconds: 5) : const Duration(seconds: 4),
  ));
}


class _EmptyView extends StatelessWidget {
  const _EmptyView({
    this.icon = Icons.grid_view_outlined,
    this.label = 'Aún no hay números registrados',
  });

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 64, color: Colors.black26),
            const SizedBox(height: 12),
            Text(
              label,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 15, color: Colors.black54),
            ),
          ],
        ),
      ),
    );
  }
}

class _TotalBar extends ConsumerWidget {
  const _TotalBar({
    required this.total,
    required this.numberCount,
    required this.isPrinting,
    required this.onPrint,
  });

  final int total;
  final int numberCount;
  final bool isPrinting;
  final VoidCallback onPrint;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final method = ref.watch(settingsControllerProvider).value ??
        BillingMethod.bluetoothPrinter;
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          border: Border(
            top: BorderSide(color: Colors.black.withValues(alpha: 0.08)),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    kCurrencyFormat.format(total),
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  Text(
                    '$numberCount número${numberCount == 1 ? '' : 's'}',
                    style: const TextStyle(color: Colors.black54),
                  ),
                ],
              ),
            ),
            FilledButton.icon(
              icon: isPrinting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Icon(_iconFor(method)),
              label: Text(method.actionLabel),
              onPressed: isPrinting ? null : onPrint,
            ),
          ],
        ),
      ),
    );
  }
}

/// Snapshot del premio "par" (fácil sobre número ganador con dígitos
/// repetidos). Solo se llena si:
///   1. La línea es fácil (sufijo `(F)` en el label, misma convención que
///      el backend en `TicketEvaluator`).
///   2. La config efectiva de la sucursal tiene `pairEasyMultiplier` no-null.
///      Ese multiplicador ES el signal — el admin lo configura solo para
///      los juegos que aplican la regla (típicamente Juega3). Antes se
///      hardcodeaba `slug === 'juega3'` y si el slug de la DB no matcheaba
///      (por ejemplo `juega-3`, `diaria3`, etc.), el snapshot nunca se
///      enviaba y todos los ganadores fácil con pareja cobraban precio
///      regular en vez del premio par.
///
/// Devuelve null si algún check falla; el backend cae al `prize` estándar.
int? _resolvePairEasyPrize(_RequestLine l, EffectiveGamePrize? o) {
  if (o == null) return null;
  final pair = o.pairEasyMultiplier;
  if (pair == null) return null;
  final isFacil = RegExp(r'\(F\)', caseSensitive: false).hasMatch(l.label);
  if (!isFacil) return null;
  return l.amount * pair;
}

class _NotFound extends StatelessWidget {
  const _NotFound({required this.gameId});

  final String gameId;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline, size: 48, color: Colors.black38),
          const SizedBox(height: 12),
          Text('Juego "$gameId" no encontrado'),
        ],
      ),
    );
  }
}
