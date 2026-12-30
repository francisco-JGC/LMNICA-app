import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';

import '../../../../core/di/injection.dart';
import '../../../../core/network/dio_client.dart';
import '../../../../core/network/network_failure_log.dart';

/// Resultado de un paso del diagnóstico.
class _Step {
  _Step(this.name, this.hint);

  final String name;

  /// Qué significa que ESTE paso falle — lo que convierte el diagnóstico
  /// en algo accionable en vez de un montón de verdes y rojos.
  final String hint;

  bool? ok;
  int? ms;
  String? detail;
}

/// Diagnóstico de conectividad.
///
/// Existe porque los reportes de "no me deja entrar" llegaban como una
/// captura del último error y nada más: imposible saber si falló el DNS, la
/// conexión, el certificado o el servidor. Cada paso se prueba por separado
/// para que el primero que falle señale la causa.
class ConnectionDiagnosticsPage extends StatefulWidget {
  const ConnectionDiagnosticsPage({super.key});

  @override
  State<ConnectionDiagnosticsPage> createState() =>
      _ConnectionDiagnosticsPageState();
}

class _ConnectionDiagnosticsPageState extends State<ConnectionDiagnosticsPage> {
  bool _running = false;
  late List<_Step> _steps = _buildSteps();

  List<_Step> _buildSteps() => [
        _Step('Resolver dirección (DNS)',
            'Falla → el teléfono no tiene internet o el DNS de la operadora está caído.'),
        _Step('Abrir conexión (TCP)',
            'Falla → hay internet pero no se llega al servidor: red de la operadora, firewall o WiFi con portal.'),
        _Step('Certificado seguro (TLS)',
            'Falla → la fecha del teléfono está mal, o es un Android viejo que no reconoce el certificado.'),
        _Step('Respuesta del servidor',
            'Falla → se llegó al servidor pero no contestó. Acá sí es problema del backend.'),
      ];

  String get _baseUrl => dotenv.maybeGet('API_BASE_URL') ?? '';
  Uri? get _uri => Uri.tryParse(_baseUrl);

  Future<void> _run() async {
    setState(() {
      _running = true;
      _steps = _buildSteps();
    });

    final uri = _uri;
    if (uri == null || uri.host.isEmpty) {
      setState(() {
        _steps.first
          ..ok = false
          ..detail = 'API_BASE_URL no configurada';
        _running = false;
      });
      return;
    }
    final host = uri.host;
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);

    // 1 · DNS
    await _measure(_steps[0], () async {
      final addrs = await InternetAddress.lookup(host)
          .timeout(const Duration(seconds: 10));
      if (addrs.isEmpty) throw const SocketException('sin direcciones');
      return addrs.first.address;
    });

    // 2 · TCP
    if (_steps[0].ok == true) {
      await _measure(_steps[1], () async {
        final s = await Socket.connect(host, port,
            timeout: const Duration(seconds: 10));
        final remote = s.remoteAddress.address;
        s.destroy();
        return remote;
      });
    }

    // 3 · TLS
    if (_steps[1].ok == true && uri.scheme == 'https') {
      await _measure(_steps[2], () async {
        final s = await SecureSocket.connect(host, port,
            timeout: const Duration(seconds: 15));
        final cert = s.peerCertificate;
        s.destroy();
        return cert == null
            ? 'sin certificado'
            : 'vence ${cert.endValidity.toLocal().toString().substring(0, 10)}';
      });
    }

    // 4 · HTTP
    if (_steps[2].ok != false) {
      await _measure(_steps[3], () async {
        final dio = getIt<DioClient>().instance;
        final r = await dio.get<dynamic>('/health');
        return 'HTTP ${r.statusCode}';
      });
    }

    if (mounted) setState(() => _running = false);
  }

  Future<void> _measure(_Step step, Future<String> Function() action) async {
    final sw = Stopwatch()..start();
    try {
      final detail = await action();
      sw.stop();
      if (!mounted) return;
      setState(() {
        step
          ..ok = true
          ..ms = sw.elapsedMilliseconds
          ..detail = detail;
      });
    } catch (e) {
      sw.stop();
      if (!mounted) return;
      setState(() {
        step
          ..ok = false
          ..ms = sw.elapsedMilliseconds
          ..detail = e is DioException ? (e.message ?? e.type.name) : '$e';
      });
    }
  }

  String _report() {
    final b = StringBuffer()
      ..writeln('DIAGNÓSTICO DE CONEXIÓN')
      ..writeln(DateTime.now().toString().substring(0, 19))
      ..writeln('Android: ${Platform.operatingSystemVersion}')
      ..writeln('Servidor: $_baseUrl')
      ..writeln('');
    for (final s in _steps) {
      final mark = s.ok == null ? '–' : (s.ok! ? 'OK' : 'FALLÓ');
      b.writeln('[$mark] ${s.name}'
          '${s.ms != null ? ' (${s.ms} ms)' : ''}'
          '${s.detail != null ? ' — ${s.detail}' : ''}');
    }
    final fails = NetworkFailureLog.instance.entries;
    b
      ..writeln('')
      ..writeln('ÚLTIMOS FALLOS DE RED (${fails.length})');
    for (final f in fails.take(20)) {
      b.writeln('  ${f.line}');
    }
    return b.toString();
  }

  @override
  Widget build(BuildContext context) {
    final fails = NetworkFailureLog.instance.entries;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Diagnóstico de conexión'),
        actions: [
          IconButton(
            tooltip: 'Copiar reporte',
            icon: const Icon(Icons.copy_all_outlined),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: _report()));
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Reporte copiado')),
              );
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Servidor: $_baseUrl',
              style: Theme.of(context).textTheme.bodySmall),
          Text('Android: ${Platform.operatingSystemVersion}',
              style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _running ? null : _run,
            icon: _running
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.play_arrow),
            label: Text(_running ? 'Probando…' : 'Probar conexión'),
          ),
          const SizedBox(height: 16),
          for (final s in _steps) _StepTile(step: s),
          const Divider(height: 32),
          Text('Últimos fallos de red (${fails.length})',
              style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 4),
          if (fails.isEmpty)
            const Text('Sin fallos registrados en esta sesión.',
                style: TextStyle(color: Colors.grey))
          else
            for (final f in fails.take(20))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(f.line,
                    style: const TextStyle(
                        fontFamily: 'monospace', fontSize: 11)),
              ),
        ],
      ),
    );
  }
}

class _StepTile extends StatelessWidget {
  const _StepTile({required this.step});

  final _Step step;

  @override
  Widget build(BuildContext context) {
    final ok = step.ok;
    final color = ok == null
        ? Colors.grey
        : (ok ? Colors.green.shade700 : Colors.red.shade700);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(
          ok == null
              ? Icons.radio_button_unchecked
              : (ok ? Icons.check_circle : Icons.cancel),
          color: color,
        ),
        title: Text(step.name),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (step.detail != null)
              Text(step.detail!, style: const TextStyle(fontSize: 12)),
            // La pista solo aparece cuando el paso falló: es ahí donde
            // sirve, y mostrarla siempre convierte la pantalla en ruido.
            if (ok == false)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(step.hint,
                    style: TextStyle(fontSize: 12, color: color)),
              ),
          ],
        ),
        trailing: step.ms == null ? null : Text('${step.ms} ms'),
      ),
    );
  }
}
