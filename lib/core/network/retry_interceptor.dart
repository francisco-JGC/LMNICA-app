import 'dart:async';

import 'package:dio/dio.dart';

import 'network_failure_log.dart';
import 'network_constants.dart';

/// Reintenta automáticamente los fallos de red TRANSITORIOS.
///
/// El motivo: en datos móviles un corte de un segundo tumbaba la operación
/// y el vendedor veía un error. La mayoría de esos cortes se resuelven
/// solos en menos de dos segundos — reintentar hace que ni se entere.
///
/// QUÉ SE REINTENTA Y QUÉ NO
///
/// Solo se reintenta lo que es seguro repetir:
///
///   - Todos los GET: por definición no cambian nada en el servidor.
///   - Los POST de la lista blanca (login): repetirlos no duplica nada.
///
/// NO se reintenta ningún otro POST/PATCH/DELETE — crear un boleto,
/// anularlo o pagar un premio. Aunque la creación de boletos es idempotente
/// por `clientRequestId`, su reintento lo maneja la pantalla de venta con
/// su propia lógica; duplicarlo acá abajo sería invisible para ella y haría
/// mucho más difícil razonar sobre qué pasó en una venta.
///
/// Tampoco se reintenta un error que el servidor sí contestó (4xx), salvo
/// los 502/503/504, que son el balanceador diciendo "todavía no puedo".
class RetryInterceptor extends Interceptor {
  RetryInterceptor({
    required Dio dio,
    this.delays = kNetworkRetryDelays,
  }) : _dio = dio;

  final Dio _dio;
  final List<Duration> delays;

  /// POST que se pueden repetir sin efectos secundarios.
  static const _retryablePostPaths = <String>{'/auth/login'};

  static const _retryableStatus = <int>{502, 503, 504};

  bool _isRetryable(DioException e) {
    final method = e.requestOptions.method.toUpperCase();
    final path = e.requestOptions.path;

    final safeVerb = method == 'GET' ||
        (method == 'POST' && _retryablePostPaths.contains(path));
    if (!safeVerb) return false;

    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.connectionError:
        return true;
      case DioExceptionType.badResponse:
        return _retryableStatus.contains(e.response?.statusCode);
      case DioExceptionType.badCertificate:
      case DioExceptionType.cancel:
      // `transformTimeout` es la app tardando en procesar la respuesta, no
      // la red: reintentar no cambia nada y duplica el trabajo.
      case DioExceptionType.transformTimeout:
      case DioExceptionType.unknown:
        return false;
    }
  }

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    if (!_isRetryable(err)) {
      NetworkFailureLog.instance.record(err);
      return handler.next(err);
    }

    final options = err.requestOptions;
    final attempt = (options.extra[kRetryAttemptKey] as int?) ?? 0;
    if (attempt >= delays.length) {
      // Se agotaron los reintentos: queda registrado con cuántos intentos
      // se hicieron, que es justo el dato que distingue "la red parpadeó"
      // de "no hay red".
      NetworkFailureLog.instance.record(err, attempts: attempt + 1);
      return handler.next(err);
    }

    await Future<void>.delayed(delays[attempt]);

    options.extra[kRetryAttemptKey] = attempt + 1;
    try {
      final response = await _dio.fetch<dynamic>(options);
      return handler.resolve(response);
    } on DioException catch (e) {
      // Vuelve a entrar por este mismo interceptor con el contador ya
      // incrementado, así que la recursión está acotada por `delays`.
      return handler.next(e);
    }
  }
}
