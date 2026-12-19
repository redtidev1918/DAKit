import 'dart:async';

import 'package:dakit_api/dakit_api.dart';
import 'package:dakit_core/dakit_core.dart';
import 'package:test/test.dart';

void main() {
  final now = DateTime.utc(2026, 8, 20, 12);
  final config = OAuthConfig(
    clientId: '12345',
    redirectUri: Uri.parse('dakit://oauth/callback'),
  );

  // DeviantArt's OAuth 2.1 authorization response (checked 2026-12-19,
  // https://deviantart.readme.io/docs/authentication), with synthetic codes.
  // Ordering follows DAViewer's native and WebView callback channels.
  test(
    'cancelled and duplicate redirects cannot consume the next login',
    () async {
      final callbacks = FakeCallbackSource();
      addTearDown(callbacks.controller.close);
      final store = MemoryPendingStore();
      final endpoint = FakeOAuthEndpoint();
      final first = Completer<Uri>();
      final diagnostics = MemoryDiagnostics();
      final coordinator = buildCoordinator(
        config: config,
        callbacks: callbacks,
        pendingStore: store,
        tokenStore: MemoryTokenStore(),
        endpoint: endpoint,
        diagnostics: diagnostics,
        launcher: FakeLauncher((uri) async {
          if (!first.isCompleted) {
            first.complete(uri);
            return;
          }
          final oldState = (await first.future).queryParameters['state']!;
          final state = uri.queryParameters['state']!;
          expect(state, isNot(oldState));
          Uri response(String code, Object state) => config.redirectUri.replace(
            queryParameters: {'code': code, 'state': state},
          );
          callbacks.add(response('previous', oldState));
          callbacks.add(response('ambiguous', [oldState, state]));
          callbacks.add(response('current', state));
          callbacks.add(response('duplicate', state));
        }),
        now: now,
      );
      final expired = expectLater(
        coordinator.authorize(),
        throwsA(
          isA<DAKitException>().having(
            (e) => e.code,
            'code',
            'oauth.transaction.cancelled',
          ),
        ),
      );
      await first.future;
      await coordinator.cancelPending();
      await expired;
      await coordinator.authorize();
      expect(endpoint.forms.single['code'], 'current');
      expect(store.value, isNull);
      expect(
        diagnostics.events.where(
          (e) => e.code == 'oauth.callback.state_mismatch',
        ),
        hasLength(2),
      );
      expect(coordinator.isAuthorizing, isFalse);
    },
  );

  test(
    'stale initial link leaves the current pending login resumable',
    () async {
      final pending = PkceFlow().start(config, now: now);
      final store = MemoryPendingStore(value: pending);
      final endpoint = FakeOAuthEndpoint();
      final callbacks = FakeCallbackSource(
        initial: config.redirectUri.replace(
          queryParameters: {'code': 'old', 'state': 'old'},
        ),
      );
      addTearDown(callbacks.controller.close);
      final coordinator = buildCoordinator(
        config: config,
        callbacks: callbacks,
        pendingStore: store,
        tokenStore: MemoryTokenStore(),
        endpoint: endpoint,
        launcher: FakeLauncher((_) async => fail('Unexpected browser')),
        now: now,
      );
      expect(await coordinator.resumePending(), isNull);
      expect(store.value, same(pending));
      expect(endpoint.forms, isEmpty);
      expect(coordinator.isAuthorizing, isFalse);
    },
  );

  test(
    'the current provider rejection terminates without exchanging',
    () async {
      final endpoint = FakeOAuthEndpoint();
      final callbacks = FakeCallbackSource();
      addTearDown(callbacks.controller.close);
      final coordinator = buildCoordinator(
        config: config,
        callbacks: callbacks,
        pendingStore: MemoryPendingStore(),
        tokenStore: MemoryTokenStore(),
        endpoint: endpoint,
        launcher: FakeLauncher((uri) async {
          callbacks.add(
            config.redirectUri.replace(
              queryParameters: {
                'state': uri.queryParameters['state']!,
                'error': 'access_denied',
              },
            ),
          );
        }),
        now: now,
      );
      await expectLater(
        coordinator.authorize(),
        throwsA(
          isA<DAKitException>().having(
            (e) => e.code,
            'code',
            'oauth.provider.access_denied',
          ),
        ),
      );
      expect(endpoint.forms, isEmpty);
      expect(coordinator.isAuthorizing, isFalse);
    },
  );

  test('stalled pending cleanup settles cancellation and cannot erase new PKCE', () async {
    final blocked = Completer<void>();
    final store = MemoryPendingStore(clearFuture: blocked.future);
    final callbacks = FakeCallbackSource();
    final launched = Completer<Uri>();
    final diagnostics = MemoryDiagnostics();
    final coordinator = buildCoordinator(
      config: config,
      callbacks: callbacks,
      pendingStore: store,
      tokenStore: MemoryTokenStore(),
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((uri) async {
        launched.complete(uri);
      }),
      diagnostics: diagnostics,
      now: now,
      recoveryLookupTimeout: const Duration(milliseconds: 10),
    );
    await coordinator.cancelPending().timeout(const Duration(seconds: 1));
    final authorization = coordinator.authorize();
    final uri = await launched.future.timeout(const Duration(seconds: 1));
    // The in-memory flow can launch, but must not write ahead of a late clear.
    expect(store.value, isNull);
    blocked.complete();
    await Future<void>.delayed(Duration.zero);
    expect(store.value?.state, uri.queryParameters['state']);
    callbacks.add(
      config.redirectUri.replace(
        queryParameters: {
          'code': 'authorization-code',
          'state': uri.queryParameters['state']!,
        },
      ),
    );
    expect((await authorization).accessToken, 'access');
    expect(store.value, isNull);
    expect(
      diagnostics.events.map((e) => e.code),
      contains('oauth.pending_cleanup.deferred'),
    );
    await callbacks.controller.close();
  });

  test(
    'stalled pending cleanup cannot block successful authorization',
    () async {
      final store = MemoryPendingStore(clearFuture: Completer<void>().future);
      final callbacks = FakeCallbackSource();
      final tokens = MemoryTokenStore();
      final coordinator = buildCoordinator(
        config: config,
        callbacks: callbacks,
        pendingStore: store,
        tokenStore: tokens,
        endpoint: FakeOAuthEndpoint(),
        launcher: FakeLauncher((uri) async {
          callbacks.add(
            config.redirectUri.replace(
              queryParameters: {
                'code': 'authorization-code',
                'state': uri.queryParameters['state']!,
              },
            ),
          );
        }),
        now: now,
        recoveryLookupTimeout: const Duration(milliseconds: 10),
      );
      expect(
        (await coordinator.authorize().timeout(const Duration(seconds: 1)))
            .accessToken,
        'access',
      );
      expect(tokens.value?.accessToken, 'access');
      expect(coordinator.isAuthorizing, isFalse);
      await callbacks.controller.close();
    },
  );

  test(
    'subscribes before launch, validates callback, and persists tokens',
    () async {
      final callbacks = FakeCallbackSource();
      final pendingStore = MemoryPendingStore();
      final tokenStore = MemoryTokenStore();
      final endpoint = FakeOAuthEndpoint();
      final diagnostics = MemoryDiagnostics();
      var launches = 0;
      final launcher = FakeLauncher((authorizationUri) async {
        launches += 1;
        expect(pendingStore.value, isNotNull);
        callbacks.add(Uri.parse('other://unrelated'));
        callbacks.add(
          config.redirectUri.replace(
            queryParameters: <String, String>{
              'code': 'authorization-code',
              'state': authorizationUri.queryParameters['state']!,
            },
          ),
        );
      });
      final coordinator = buildCoordinator(
        config: config,
        callbacks: callbacks,
        pendingStore: pendingStore,
        tokenStore: tokenStore,
        endpoint: endpoint,
        launcher: launcher,
        diagnostics: diagnostics,
        now: now,
      );

      final tokens = await coordinator.authorize();

      expect(launches, 1);
      expect(tokens.accessToken, 'access');
      expect(tokenStore.value?.accessToken, 'access');
      expect(pendingStore.value, isNull);
      expect(endpoint.forms.single, isNot(contains('client_secret')));
      expect(
        diagnostics.events.map((event) => event.code),
        containsAll(<String>[
          'oauth.transaction.created',
          'oauth.browser.opened',
          'oauth.callback.validated',
          'oauth.session.saved',
        ]),
      );
    },
  );

  test(
    'coalesces concurrent authorization requests into one browser launch',
    () async {
      final callbacks = FakeCallbackSource();
      final pendingStore = MemoryPendingStore();
      final tokenStore = MemoryTokenStore();
      final endpoint = FakeOAuthEndpoint();
      var launches = 0;
      final launcher = FakeLauncher((authorizationUri) async {
        launches += 1;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        callbacks.add(
          config.redirectUri.replace(
            queryParameters: <String, String>{
              'code': 'authorization-code',
              'state': authorizationUri.queryParameters['state']!,
            },
          ),
        );
      });
      final coordinator = buildCoordinator(
        config: config,
        callbacks: callbacks,
        pendingStore: pendingStore,
        tokenStore: tokenStore,
        endpoint: endpoint,
        launcher: launcher,
        now: now,
      );

      final results = await Future.wait(<Future<AuthTokens>>[
        coordinator.authorize(),
        coordinator.authorize(),
      ]);

      expect(launches, 1);
      expect(endpoint.forms, hasLength(1));
      expect(results.map((value) => value.accessToken), everyElement('access'));
    },
  );

  test('pending cleanup failure cannot roll back a saved login', () async {
    final callbacks = FakeCallbackSource();
    final pendingStore = MemoryPendingStore(failClear: true);
    final tokenStore = MemoryTokenStore();
    final diagnostics = MemoryDiagnostics();
    final coordinator = buildCoordinator(
      config: config,
      callbacks: callbacks,
      pendingStore: pendingStore,
      tokenStore: tokenStore,
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((authorizationUri) async {
        callbacks.add(
          config.redirectUri.replace(
            queryParameters: <String, String>{
              'code': 'authorization-code',
              'state': authorizationUri.queryParameters['state']!,
            },
          ),
        );
      }),
      diagnostics: diagnostics,
      now: now,
    );

    final tokens = await coordinator.authorize();

    expect(tokens.accessToken, 'access');
    expect(tokenStore.value?.accessToken, 'access');
    expect(pendingStore.value, isNotNull);
    expect(
      diagnostics.events.map((event) => event.code),
      containsAll(<String>[
        'oauth.pending_cleanup.deferred',
        'oauth.session.saved',
      ]),
    );
  });

  test('pending persistence failure cannot block a live login', () async {
    final callbacks = FakeCallbackSource();
    final pendingStore = MemoryPendingStore(failWrite: true);
    final tokenStore = MemoryTokenStore();
    final diagnostics = MemoryDiagnostics();
    final coordinator = buildCoordinator(
      config: config,
      callbacks: callbacks,
      pendingStore: pendingStore,
      tokenStore: tokenStore,
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((authorizationUri) async {
        callbacks.add(
          config.redirectUri.replace(
            queryParameters: <String, String>{
              'code': 'authorization-code',
              'state': authorizationUri.queryParameters['state']!,
            },
          ),
        );
      }),
      diagnostics: diagnostics,
      now: now,
    );

    final tokens = await coordinator.authorize();

    expect(tokens.accessToken, 'access');
    expect(tokenStore.value?.accessToken, 'access');
    expect(pendingStore.value, isNull);
    expect(
      diagnostics.events.map((event) => event.code),
      contains('oauth.pending_persistence.unavailable'),
    );
  });

  test('pending cleanup failure cannot block cancellation or retry', () async {
    final callbacks = FakeCallbackSource();
    final pendingStore = MemoryPendingStore(failClear: true);
    final launched = Completer<void>();
    var launches = 0;
    final coordinator = buildCoordinator(
      config: config,
      callbacks: callbacks,
      pendingStore: pendingStore,
      tokenStore: MemoryTokenStore(),
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((authorizationUri) async {
        launches += 1;
        if (launches == 1) {
          launched.complete();
          return;
        }
        callbacks.add(
          config.redirectUri.replace(
            queryParameters: <String, String>{
              'code': 'retry-code',
              'state': authorizationUri.queryParameters['state']!,
            },
          ),
        );
      }),
      now: now,
    );

    final authorization = coordinator.authorize();
    await launched.future;
    await coordinator.cancelPending();

    await expectLater(
      authorization,
      throwsA(
        isA<DAKitException>().having(
          (error) => error.code,
          'code',
          'oauth.transaction.cancelled',
        ),
      ),
    );
    expect(coordinator.isAuthorizing, isFalse);

    final retried = await coordinator.authorize();
    expect(retried.accessToken, 'access');
    expect(launches, 2);
  });

  test('resumes a cold-start transaction from the initial callback', () async {
    final pending = PendingAuthorization(
      authorizationUri: Uri(
        scheme: 'https',
        host: 'www.deviantart.com',
        path: '/oauth2/authorize',
      ),
      state: 'persisted-state',
      codeVerifier: 'persisted-verifier',
      createdAt: DateTime.utc(2026, 8, 20, 11, 59),
    );
    final callbacks = FakeCallbackSource(
      initial: Uri.parse(
        'dakit://oauth/callback?code=cold-code&state=persisted-state',
      ),
    );
    final pendingStore = MemoryPendingStore(value: pending);
    final tokenStore = MemoryTokenStore();
    final endpoint = FakeOAuthEndpoint();
    final coordinator = buildCoordinator(
      config: config,
      callbacks: callbacks,
      pendingStore: pendingStore,
      tokenStore: tokenStore,
      endpoint: endpoint,
      launcher: FakeLauncher((_) async {}),
      now: now,
    );

    final tokens = await coordinator.resumePending();

    expect(tokens?.accessToken, 'access');
    expect(endpoint.forms.single['code'], 'cold-code');
    expect(endpoint.forms.single['code_verifier'], 'persisted-verifier');
  });

  test('reports a typed callback timeout and clears stale state', () async {
    final callbacks = FakeCallbackSource();
    final pendingStore = MemoryPendingStore();
    final coordinator = buildCoordinator(
      config: config,
      callbacks: callbacks,
      pendingStore: pendingStore,
      tokenStore: MemoryTokenStore(),
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((_) async {}),
      now: now,
      timeout: const Duration(milliseconds: 5),
    );

    await expectLater(
      coordinator.authorize(),
      throwsA(
        isA<DAKitException>().having(
          (error) => error.code,
          'code',
          'oauth.callback.timeout',
        ),
      ),
    );
    expect(pendingStore.value, isNull);
  });

  test('unresponsive cold-start native lookup retains credentials', () async {
    final pendingStore = MemoryPendingStore();
    final coordinator = buildCoordinator(
      config: config,
      callbacks: FakeCallbackSource(initialFuture: Completer<Uri?>().future),
      pendingStore: pendingStore,
      tokenStore: MemoryTokenStore(),
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((_) async {}),
      now: now,
      recoveryLookupTimeout: const Duration(milliseconds: 5),
    );
    expect(await coordinator.resumePending(), isNull);
    expect(pendingStore.readCount, 0);
    expect(pendingStore.clearCount, 0);
    expect(coordinator.isAuthorizing, isFalse);
  });

  test('cancelled lookup cannot resume a late initial callback', () async {
    final initial = Completer<Uri?>();
    final pendingStore = MemoryPendingStore();
    final coordinator = buildCoordinator(
      config: config,
      callbacks: FakeCallbackSource(initialFuture: initial.future),
      pendingStore: pendingStore,
      tokenStore: MemoryTokenStore(),
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((_) async {}),
      now: now,
    );
    final recovering = coordinator.resumePending();
    await coordinator.cancelPending();
    initial.complete(Uri.parse('dakit://oauth/callback?code=late&state=stale'));
    expect(await recovering, isNull);
    expect(pendingStore.readCount, 0);
    expect(coordinator.isAuthorizing, isFalse);
  });

  test('native initial lookup failure does not fail normal startup', () async {
    final source = FakeCallbackSource(
      initialFuture: Future<Uri?>.error(StateError('native unavailable')),
    );
    final coordinator = buildCoordinator(
      config: config,
      callbacks: source,
      pendingStore: MemoryPendingStore(),
      tokenStore: MemoryTokenStore(),
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((_) async {}),
      now: now,
    );
    expect(await coordinator.resumePending(), isNull);
  });

  test('unresponsive persisted lookup does not clear credentials', () async {
    final pendingStore = MemoryPendingStore(
      readFuture: Completer<PendingAuthorization?>().future,
    );
    final coordinator = buildCoordinator(
      config: config,
      callbacks: FakeCallbackSource(
        initial: Uri.parse('dakit://oauth/callback?code=cold&state=persisted'),
      ),
      pendingStore: pendingStore,
      tokenStore: MemoryTokenStore(),
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((_) async {}),
      now: now,
      recoveryLookupTimeout: const Duration(milliseconds: 5),
    );
    expect(await coordinator.resumePending(), isNull);
    expect(pendingStore.readCount, 1);
    expect(pendingStore.clearCount, 0);
  });

  test(
    'late failed native launch cannot clear the next PKCE transaction',
    () async {
      final launch = Completer<void>();
      final secondLaunched = Completer<void>();
      final callbacks = FakeCallbackSource();
      final pendingStore = MemoryPendingStore();
      var launches = 0;
      final coordinator = buildCoordinator(
        config: config,
        callbacks: callbacks,
        pendingStore: pendingStore,
        tokenStore: MemoryTokenStore(),
        endpoint: FakeOAuthEndpoint(),
        launcher: FakeLauncher((_) {
          if (++launches == 1) return launch.future;
          secondLaunched.complete();
          return Future<void>.value();
        }),
        now: now,
        timeout: const Duration(milliseconds: 30),
      );
      await expectLater(
        coordinator.authorize(),
        throwsA(isA<DAKitException>()),
      );
      final second = coordinator.authorize();
      final outcome = expectLater(second, throwsA(isA<DAKitException>()));
      await secondLaunched.future;
      final pending = pendingStore.value;
      launch.completeError(StateError('old launch failed'));
      await Future<void>.delayed(Duration.zero);
      expect(pendingStore.value, same(pending));
      await coordinator.cancelPending();
      await outcome;
    },
  );

  test('a stuck browser launch is covered by the callback deadline', () async {
    final pendingStore = MemoryPendingStore();
    final coordinator = buildCoordinator(
      config: config,
      callbacks: FakeCallbackSource(),
      pendingStore: pendingStore,
      tokenStore: MemoryTokenStore(),
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((_) => Completer<void>().future),
      now: now,
      timeout: const Duration(milliseconds: 5),
    );
    await expectLater(
      coordinator.authorize().timeout(const Duration(seconds: 1)),
      throwsA(
        isA<DAKitException>().having(
          (error) => error.code,
          'code',
          'oauth.callback.timeout',
        ),
      ),
    );
    expect(coordinator.isAuthorizing, isFalse);
    expect(pendingStore.value, isNull);
  });

  test('cancellation interrupts a stuck launcher and permits retry', () async {
    final callbacks = FakeCallbackSource();
    final launched = Completer<void>();
    var launches = 0;
    final coordinator = buildCoordinator(
      config: config,
      callbacks: callbacks,
      pendingStore: MemoryPendingStore(),
      tokenStore: MemoryTokenStore(),
      endpoint: FakeOAuthEndpoint(),
      launcher: FakeLauncher((uri) {
        if (++launches == 1) {
          launched.complete();
          return Completer<void>().future;
        }
        callbacks.add(
          config.redirectUri.replace(
            queryParameters: {
              'code': 'retry-code',
              'state': uri.queryParameters['state']!,
            },
          ),
        );
        return Future<void>.value();
      }),
      now: now,
    );
    final authorization = coordinator.authorize();
    await launched.future;
    final assertion = expectLater(
      authorization.timeout(const Duration(seconds: 1)),
      throwsA(
        isA<DAKitException>().having(
          (error) => error.code,
          'code',
          'oauth.transaction.cancelled',
        ),
      ),
    );
    await coordinator.cancelPending();
    await assertion;
    expect((await coordinator.authorize()).accessToken, 'access');
    expect(launches, 2);
  });

  test('diagnostic sink failure cannot abort OAuth or token commit', () async {
    final callbacks = FakeCallbackSource();
    final tokens = MemoryTokenStore();
    final coordinator = buildCoordinator(
      config: config,
      callbacks: callbacks,
      pendingStore: MemoryPendingStore(),
      tokenStore: tokens,
      endpoint: FakeOAuthEndpoint(),
      diagnostics: ThrowingDiagnostics(),
      launcher: FakeLauncher((uri) async {
        callbacks.add(
          config.redirectUri.replace(
            queryParameters: {
              'code': 'code',
              'state': uri.queryParameters['state']!,
            },
          ),
        );
      }),
      now: now,
    );
    expect((await coordinator.authorize()).accessToken, 'access');
    expect(tokens.value?.accessToken, 'access');
  });

  test(
    'cancels an active browser transaction without waiting for timeout',
    () async {
      final callbacks = FakeCallbackSource();
      final pendingStore = MemoryPendingStore();
      final tokenStore = MemoryTokenStore();
      final launched = Completer<void>();
      final coordinator = buildCoordinator(
        config: config,
        callbacks: callbacks,
        pendingStore: pendingStore,
        tokenStore: tokenStore,
        endpoint: FakeOAuthEndpoint(),
        launcher: FakeLauncher((_) async => launched.complete()),
        now: now,
      );

      final authorization = coordinator.authorize();
      await launched.future;
      await coordinator.cancelPending();

      await expectLater(
        authorization,
        throwsA(
          isA<DAKitException>().having(
            (error) => error.code,
            'code',
            'oauth.transaction.cancelled',
          ),
        ),
      );
      expect(pendingStore.value, isNull);
      expect(tokenStore.value, isNull);
    },
  );

  test(
    'startup recovery returns promptly when no cold-start callback exists',
    () async {
      final pending = PendingAuthorization(
        authorizationUri: Uri.https('www.deviantart.com', '/oauth2/authorize'),
        state: 'persisted-state',
        codeVerifier: 'persisted-verifier',
        createdAt: DateTime.utc(2026, 8, 20, 11, 59),
      );
      final pendingStore = MemoryPendingStore(value: pending);
      final coordinator = buildCoordinator(
        config: config,
        callbacks: FakeCallbackSource(),
        pendingStore: pendingStore,
        tokenStore: MemoryTokenStore(),
        endpoint: FakeOAuthEndpoint(),
        launcher: FakeLauncher((_) async {}),
        now: now,
      );

      final result = await coordinator.resumePending();

      expect(result, isNull);
      expect(pendingStore.value, same(pending));
      expect(pendingStore.readCount, 0);
      expect(coordinator.isAuthorizing, isFalse);
    },
  );

  test(
    'unreadable cold-start recovery returns to a clean retry state',
    () async {
      final pendingStore = MemoryPendingStore(failRead: true);
      final diagnostics = MemoryDiagnostics();
      final coordinator = buildCoordinator(
        config: config,
        callbacks: FakeCallbackSource(
          initial: Uri.parse(
            'dakit://oauth/callback?code=cold-code&state=unknown',
          ),
        ),
        pendingStore: pendingStore,
        tokenStore: MemoryTokenStore(),
        endpoint: FakeOAuthEndpoint(),
        launcher: FakeLauncher((_) async {}),
        diagnostics: diagnostics,
        now: now,
      );

      expect(await coordinator.resumePending(), isNull);
      expect(coordinator.isAuthorizing, isFalse);
      expect(
        diagnostics.events.map((event) => event.code),
        contains('oauth.pending_recovery.unavailable'),
      );
    },
  );
}

OAuthAuthorizationCoordinator buildCoordinator({
  required OAuthConfig config,
  required FakeCallbackSource callbacks,
  required MemoryPendingStore pendingStore,
  required MemoryTokenStore tokenStore,
  required FakeOAuthEndpoint endpoint,
  required FakeLauncher launcher,
  required DateTime now,
  DiagnosticSink diagnostics = const NoopDiagnosticSink(),
  Duration timeout = const Duration(minutes: 10),
  Duration recoveryLookupTimeout = const Duration(seconds: 5),
}) {
  final tokenClient = OAuthTokenClient(
    endpoint: endpoint,
    diagnostics: diagnostics,
    now: () => now,
  );
  final session = OAuthSession(
    config: config,
    store: tokenStore,
    tokenClient: tokenClient,
    now: () => now,
  );
  return OAuthAuthorizationCoordinator(
    config: config,
    launcher: launcher,
    callbacks: callbacks,
    pendingStore: pendingStore,
    tokenClient: tokenClient,
    session: session,
    diagnostics: diagnostics,
    now: () => now,
    timeout: timeout,
    recoveryLookupTimeout: recoveryLookupTimeout,
  );
}

final class FakeCallbackSource implements InitialCallbackUriSource {
  FakeCallbackSource({this.initial, this.initialFuture});

  final Uri? initial;
  final Future<Uri?>? initialFuture;
  final StreamController<Uri> controller = StreamController<Uri>.broadcast();

  void add(Uri uri) => controller.add(uri);

  @override
  Future<Uri?> initialUri() async =>
      initialFuture == null ? initial : await initialFuture;

  @override
  Stream<Uri> get uris => controller.stream;
}

final class FakeLauncher implements ExternalUriLauncher {
  const FakeLauncher(this.callback);

  final Future<void> Function(Uri uri) callback;

  @override
  Future<void> launch(Uri uri) => callback(uri);
}

final class MemoryPendingStore implements PendingAuthorizationStore {
  MemoryPendingStore({
    this.value,
    this.failClear = false,
    this.failRead = false,
    this.failWrite = false,
    this.readFuture,
    this.clearFuture,
  });

  PendingAuthorization? value;
  final bool failClear;
  final bool failRead;
  final bool failWrite;
  final Future<PendingAuthorization?>? readFuture;
  final Future<void>? clearFuture;
  int readCount = 0;
  int clearCount = 0;

  @override
  Future<void> clear() async {
    clearCount += 1;
    await clearFuture;
    if (failClear) {
      throw const DAKitException(
        kind: DAKitFailureKind.storage,
        code: 'pending_authorization_store.clear_failed',
        message: 'Unable to clear pending authorization.',
      );
    }
    value = null;
  }

  @override
  Future<PendingAuthorization?> read() async {
    readCount += 1;
    if (failRead) {
      throw const DAKitException(
        kind: DAKitFailureKind.storage,
        code: 'pending_authorization_store.read_failed',
        message: 'Unable to read pending authorization.',
      );
    }
    return readFuture == null ? value : await readFuture;
  }

  @override
  Future<void> write(PendingAuthorization pending) async {
    if (failWrite) {
      throw const DAKitException(
        kind: DAKitFailureKind.storage,
        code: 'pending_authorization_store.write_failed',
        message: 'Unable to write pending authorization.',
      );
    }
    value = pending;
  }
}

final class MemoryTokenStore implements TokenStore {
  AuthTokens? value;

  @override
  Future<void> clear() async => value = null;

  @override
  Future<AuthTokens?> read() async => value;

  @override
  Future<void> write(AuthTokens tokens) async => value = tokens;
}

final class FakeOAuthEndpoint implements OAuthEndpoint {
  final List<Map<String, String>> forms = <Map<String, String>>[];

  @override
  Future<Map<String, Object?>> postForm(
    Uri endpoint,
    Map<String, String> form,
  ) async {
    forms.add(Map<String, String>.of(form));
    return <String, Object?>{
      'access_token': 'access',
      'token_type': 'Bearer',
      'refresh_token': 'refresh',
      'expires_in': 3600,
      'scope': 'basic browse',
    };
  }
}

final class MemoryDiagnostics implements DiagnosticSink {
  final List<DiagnosticEvent> events = <DiagnosticEvent>[];

  @override
  void add(DiagnosticEvent event) => events.add(event);
}

final class ThrowingDiagnostics implements DiagnosticSink {
  @override
  void add(DiagnosticEvent event) => throw StateError('Sink unavailable');
}
