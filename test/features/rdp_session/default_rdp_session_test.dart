import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medlink_connect/core/exceptions.dart';
import 'package:medlink_connect/core/rdp_session.dart';
import 'package:medlink_connect/features/rdp_session/default_rdp_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.medlinkconnect/rdp_session');
  final log = <MethodCall>[];

  TestDefaultBinaryMessenger messenger() =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void mock(Future<Object?> Function(MethodCall call) handler) {
    messenger().setMockMethodCallHandler(channel, (call) {
      log.add(call);
      return handler(call);
    });
  }

  setUp(() {
    log.clear();
    mock((call) async {
      switch (call.method) {
        case 'isEmbeddedRdpAvailable':
          return true;
        case 'createSession':
          return <String, int>{'sessionId': 7, 'textureId': 11};
        case 'connect':
          return true;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    messenger().setMockMethodCallHandler(channel, null);
  });

  group('isAvailable', () {
    test('returns the native capability', () async {
      final session = DefaultRdpSession();
      expect(await session.isAvailable(), isTrue);
      expect(log.single.method, 'isEmbeddedRdpAvailable');
      await session.dispose();
    });

    test('returns false when the plugin is missing', () async {
      messenger().setMockMethodCallHandler(channel, null);
      final session = DefaultRdpSession();
      expect(await session.isAvailable(), isFalse);
      await session.dispose();
    });

    test('returns false on platform errors', () async {
      mock((_) async => throw PlatformException(code: 'boom'));
      final session = DefaultRdpSession();
      expect(await session.isAvailable(), isFalse);
      await session.dispose();
    });
  });

  group('createSession', () {
    test('returns the native ids and forwards events', () async {
      final session = DefaultRdpSession();
      final handle = await session.createSession();
      expect(handle.sessionId, 7);
      expect(handle.textureId, 11);

      final eventFuture = session.events.first;
      const codec = StandardMethodCodec();
      await messenger().handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(const MethodCall('onState', {
          'sessionId': 7,
          'state': 'connected',
          'message': '',
        })),
        (_) {},
      );

      final event = await eventFuture;
      expect(event.sessionId, 7);
      expect(event.state, RdpSessionState.connected);
      expect(event.message, isNull);
      await session.dispose();
    });

    test('throws when the payload is invalid', () async {
      mock((_) async => <String, int>{'sessionId': 7});
      final session = DefaultRdpSession();
      await expectLater(
        session.createSession(),
        throwsA(isA<RdpLaunchException>()),
      );
      await session.dispose();
    });

    test('throws when the plugin is missing', () async {
      messenger().setMockMethodCallHandler(channel, null);
      final session = DefaultRdpSession();
      await expectLater(
        session.createSession(),
        throwsA(isA<RdpLaunchException>()),
      );
      await session.dispose();
    });
  });

  group('connect', () {
    test('forwards the request and certificate preference', () async {
      final session = DefaultRdpSession();
      await session.connect(
        sessionId: 7,
        request: const RdpSessionRequest(
          host: '10.0.0.5',
          port: 3390,
          username: 'medico',
          domain: 'HOSPITAL',
        ),
        password: 'secret',
        ignoreCertificate: true,
        width: 1920,
        height: 1080,
      );

      final call = log.last;
      expect(call.method, 'connect');
      expect(call.arguments, {
        'sessionId': 7,
        'host': '10.0.0.5',
        'port': 3390,
        'username': 'medico',
        'password': 'secret',
        'domain': 'HOSPITAL',
        'ignoreCertificate': true,
        'trustedFingerprint': '',
        'width': 1920,
        'height': 1080,
      });
      await session.dispose();
    });

    test('throws when the engine does not start', () async {
      mock((_) async => false);
      final session = DefaultRdpSession();
      await expectLater(
        session.connect(
          sessionId: 7,
          request: const RdpSessionRequest(host: '10.0.0.5'),
        ),
        throwsA(isA<RdpLaunchException>()),
      );
      await session.dispose();
    });
  });

  group('state mapping', () {
    test('maps failed states and treats unknown values as idle', () async {
      final session = DefaultRdpSession();
      await session.createSession();

      final events = <RdpSessionEvent>[];
      final subscription = session.events.listen(events.add);

      Future<void> emit(String state) => messenger().handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('onState', {'sessionId': 7, 'state': state}),
            ),
            (_) {},
          );

      await emit('failed');
      await emit('weird');
      await Future<void>.delayed(Duration.zero);

      expect(events.map((event) => event.state), [
        RdpSessionState.failed,
        RdpSessionState.idle,
      ]);
      expect(events.every((event) => event.message == null), isTrue);

      await subscription.cancel();
      await session.dispose();
    });
  });

  group('platform errors', () {
    test('reports the engine message when createSession fails', () async {
      mock((_) async => throw PlatformException(code: 'x', message: 'motor'));
      final session = DefaultRdpSession();
      await expectLater(
        session.createSession(),
        throwsA(
          isA<RdpLaunchException>()
              .having((e) => e.message, 'message', 'motor'),
        ),
      );
      await session.dispose();
    });

    test('falls back to a generic message without a platform one', () async {
      mock((_) async => throw PlatformException(code: 'x'));
      final session = DefaultRdpSession();
      await expectLater(
        session.createSession(),
        throwsA(isA<RdpLaunchException>().having(
          (e) => e.message,
          'message',
          'No se pudo crear la sesión RDP embebida.',
        )),
      );
      await session.dispose();
    });

    test('reports the engine message when connect fails', () async {
      mock((_) async =>
          throw PlatformException(code: 'x', message: 'rechazado'));
      final session = DefaultRdpSession();
      await expectLater(
        session.connect(
          sessionId: 7,
          request: const RdpSessionRequest(host: '10.0.0.5'),
        ),
        throwsA(isA<RdpLaunchException>().having(
          (e) => e.message,
          'message',
          'rechazado',
        )),
      );
      await session.dispose();
    });

    test('falls back to a generic message when connect has none', () async {
      mock((_) async => throw PlatformException(code: 'x'));
      final session = DefaultRdpSession();
      await expectLater(
        session.connect(
          sessionId: 7,
          request: const RdpSessionRequest(host: '10.0.0.5'),
        ),
        throwsA(isA<RdpLaunchException>().having(
          (e) => e.message,
          'message',
          'No se pudo iniciar la sesión RDP embebida.',
        )),
      );
      await session.dispose();
    });

    test('connect reports a missing plugin', () async {
      messenger().setMockMethodCallHandler(channel, null);
      final session = DefaultRdpSession();
      await expectLater(
        session.connect(
          sessionId: 7,
          request: const RdpSessionRequest(host: '10.0.0.5'),
        ),
        throwsA(isA<RdpLaunchException>()),
      );
      await session.dispose();
    });
  });

  group('disconnect', () {
    test('forwards the session id to the engine', () async {
      final session = DefaultRdpSession();
      await session.disconnect(sessionId: 7);
      expect(log.last.method, 'disconnect');
      expect(log.last.arguments, {'sessionId': 7});
      await session.dispose();
    });

    test('is best-effort without a plugin', () async {
      final session = DefaultRdpSession();
      messenger().setMockMethodCallHandler(channel, null);
      await session.disconnect(sessionId: 7);
      await session.dispose();
    });

    test('ignores platform errors', () async {
      mock((_) async => throw PlatformException(code: 'x'));
      final session = DefaultRdpSession();
      await session.disconnect(sessionId: 7);
      await session.destroySession(sessionId: 7);
      await session.sendKey(sessionId: 7, flags: 0, scancode: 1);
      await session.dispose();
    });
  });

  group('input and cleanup', () {
    test('sends mouse, key and unicode input', () async {
      final session = DefaultRdpSession();
      await session.sendMouse(sessionId: 7, flags: 1, x: 2, y: 3);
      await session.sendKey(sessionId: 7, flags: 4, scancode: 5);
      await session.sendUnicode(sessionId: 7, flags: 6, codepoint: 65);

      expect(log.map((call) => call.method), [
        'sendMouse',
        'sendKey',
        'sendUnicode',
      ]);
      await session.dispose();
    });

    test('destroys the owned session on dispose', () async {
      final session = DefaultRdpSession();
      await session.createSession();
      await session.dispose();

      expect(log.map((call) => call.method), contains('destroySession'));
      expect(log.last.arguments, {'sessionId': 7});
    });

    test('destroySession is best-effort without a plugin', () async {
      final session = DefaultRdpSession();
      messenger().setMockMethodCallHandler(channel, null);
      await session.destroySession(sessionId: 7);
      await session.dispose();
    });

    test('input is best-effort without a plugin', () async {
      final session = DefaultRdpSession();
      messenger().setMockMethodCallHandler(channel, null);
      await session.sendMouse(sessionId: 7, flags: 1, x: 2, y: 3);
      await session.sendKey(sessionId: 7, flags: 4, scancode: 5);
      await session.sendUnicode(sessionId: 7, flags: 6, codepoint: 65);
      await session.dispose();
    });
  });

  group('multiple sessions', () {
    const codec = StandardMethodCodec();

    Future<void> emit(int sessionId, String state) async {
      await messenger().handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(MethodCall('onState', {
          'sessionId': sessionId,
          'state': state,
          'message': '',
        })),
        (_) {},
      );
    }

    test('keeps every session subscribed at the same time', () async {
      var nextId = 100;
      mock((call) async {
        if (call.method == 'createSession') {
          nextId++;
          return <String, int>{
            'sessionId': nextId,
            'textureId': nextId * 10,
          };
        }
        return null;
      });

      final session = DefaultRdpSession();
      final first = await session.createSession();
      final second = await session.createSession();

      final events = <RdpSessionEvent>[];
      final subscription = session.events.listen(events.add);

      await emit(first.sessionId, 'connecting');
      await emit(second.sessionId, 'connected');
      await Future<void>.delayed(Duration.zero);

      expect(events.map((event) => event.sessionId), [
        first.sessionId,
        second.sessionId,
      ]);
      expect(events.map((event) => event.state), [
        RdpSessionState.connecting,
        RdpSessionState.connected,
      ]);

      await subscription.cancel();
      await session.dispose();
    });

    test('destroying one session keeps the others subscribed', () async {
      var nextId = 200;
      mock((call) async {
        if (call.method == 'createSession') {
          nextId++;
          return <String, int>{
            'sessionId': nextId,
            'textureId': nextId * 10,
          };
        }
        return null;
      });

      final session = DefaultRdpSession();
      final first = await session.createSession();
      final second = await session.createSession();

      final events = <RdpSessionEvent>[];
      final subscription = session.events.listen(events.add);

      await session.destroySession(sessionId: first.sessionId);
      await emit(first.sessionId, 'disconnected');
      await emit(second.sessionId, 'disconnected');
      await Future<void>.delayed(Duration.zero);

      expect(events.map((event) => event.sessionId), [second.sessionId]);

      await subscription.cancel();
      await session.dispose();
    });

    test('dispose destroys every session it created', () async {
      var nextId = 300;
      mock((call) async {
        if (call.method == 'createSession') {
          nextId++;
          return <String, int>{
            'sessionId': nextId,
            'textureId': nextId * 10,
          };
        }
        return null;
      });

      final session = DefaultRdpSession();
      final first = await session.createSession();
      final second = await session.createSession();
      await session.dispose();

      final destroyed = log
          .where((call) => call.method == 'destroySession')
          .map((call) => (call.arguments as Map)['sessionId'])
          .toSet();
      expect(destroyed, {first.sessionId, second.sessionId});
    });
  });
}
