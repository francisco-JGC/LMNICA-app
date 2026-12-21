import 'package:equatable/equatable.dart';

class TicketReceipt extends Equatable {
  const TicketReceipt({
    required this.id,
    required this.folio,
    required this.drawAt,
    required this.total,
    required this.totalPrize,
    required this.count,
    required this.createdAt,
  });

  final String id;
  final String folio;
  final DateTime drawAt;
  final int total;
  final int totalPrize;
  final int count;

  /// Momento en que el BACKEND registró el boleto.
  ///
  /// Es lo que debe imprimirse como "Fecha", nunca `DateTime.now()`: si el
  /// backend devuelve un boleto preexistente (idempotencia por
  /// `clientRequestId`), la hora local sería la del reintento y el papel
  /// parecería una venta distinta del mismo folio.
  final DateTime createdAt;

  @override
  List<Object?> get props =>
      [id, folio, drawAt, total, totalPrize, count, createdAt];
}
