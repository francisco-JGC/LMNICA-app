import 'dart:collection';

import 'package:dio/dio.dart';

/// Un fallo de red registrado, con el contexto mínimo para diagnosticar.
class NetworkFailure {
  const NetworkFailure({
    required this.at,
    required this.method,
    required this.path,
    required this.kind,
    required this.detail,
    required this.attempts,
  });

  final DateTime at;
  final String method;
  final String path;

  /// Tipo de fallo en lenguaje corto: `timeout-conexión`, `conexión-cortada`,
  /// `timeout-respuesta`, `http-503`…
  final String kind;
  final String detail;

  /// Cuántos intentos se hicieron antes de rendirse (1 = no se reintentó).
  final int attempts;

  String get line =>
      '${at.toIso8601String().substring(11, 19)}  $method $path  '
      '→ $kind${attempts > 1 ? '  (x$attempts)' : ''}';
}

/// Bitácora en memoria de los últimos fallos de red.
///
/// Existe porque un vendedor reportando "no me deja entrar" no deja ningún
/// rastro: la captura de pantalla muestra el último error y nada más. Con
/// esto se puede ver si falla siempre a la misma hora, siempre en el mismo
/// endpoint, o si son cortes sueltos y aislados.
///
/// Deliberadamente en memoria y acotada: no es telemetría ni se envía a
/// ningún lado — se consulta desde la pantalla de diagnóstico del propio
/// teléfono.
class NetworkFailureLog {
  NetworkFailureLog._();

  static final NetworkFailureLog instance = NetworkFailureLog._();

  static const _maxEntries = 50;
  final Queue<NetworkFailure> _entries = Queue<NetworkFailure>();

  List<NetworkFailure> get entries => _entries.toList().reversed.toList();

  int get count => _entries.length;

  void clear() => _entries.clear();

  void record(DioException e, {int attempts = 1}) {
    _entries.addLast(NetworkFailure(
      at: DateTime.now(),
      method: e.requestOptions.method,
      path: e.requestOptions.path,
      kind: describeKind(e),
      detail: e.message ?? e.type.name,
      attempts: attempts,
    ));
    while (_entries.length > _maxEntries) {
      _entries.removeFirst();
    }
  }

  /// Traduce el tipo de Dio a una etiqueta corta y accionable.
  static String describeKind(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
        return 'timeout-conexión';
      case DioExceptionType.sendTimeout:
        return 'timeout-envío';
      case DioExceptionType.receiveTimeout:
        return 'timeout-respuesta';
      case DioExceptionType.connectionError:
        return 'conexión-cortada';
      case DioExceptionType.badCertificate:
        return 'certificado-rechazado';
      case DioExceptionType.cancel:
        return 'cancelado';
      case DioExceptionType.badResponse:
        return 'http-${e.response?.statusCode ?? '?'}';
      case DioExceptionType.transformTimeout:
        return 'timeout-procesamiento';
      case DioExceptionType.unknown:
        return 'desconocido';
    }
  }
}
