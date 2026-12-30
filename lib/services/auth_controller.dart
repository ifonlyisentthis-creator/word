import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'push_service.dart';
import 'revenuecat_controller.dart';

class AuthController extends ChangeNotifier {
  AuthController({
    required this._supabaseClient,
    required this._revenueCatController,
    required String redirectUrl,
    required this._pushService,
  });

  final SupabaseClient _supabaseClient;
  final RevenueCatController _revenueCatController;
  final PushService _pushService;

  bool _googleInitialized = false;

  Future<void> _ensureGoogleInit() async {
    if (_googleInitialized) return;
    const webClientId = String.fromEnvironment('GOOGLE_WEB_CLIENT_ID');
    await GoogleSignIn.instance.initialize(
      serverClientId: webClientId.isEmpty ? null : webClientId,
    );
    _googleInitialized = true;
  }

  StreamSubscription<AuthState>? _authSubscription;
  Session? _session;
  User? _user;
  AuthFailure? _lastFailure;
  bool _isLoading = false;
  bool _signingOut = false;
  String? _servicesBoundUserId;
  bool _canBindUserServices = false;

  Session? get session => _session;
  User? get user => _user;
  AuthFailure? get lastFailure => _lastFailure;
  bool get isLoading => _isLoading;
  bool get isSignedIn => _session != null;
  bool get isSigningOut => _signingOut;

  /// Fast sync init: reads cached session + starts auth listener.
  /// No network calls — takes <1ms. Call before runApp().
  void quickInit() {
    _session = _supabaseClient.auth.currentSession;
    _user = _session?.user;
    _authSubscription = _supabaseClient.auth.onAuthStateChange.listen((
      data,
    ) async {
      await _handleAuthState(data);
    });
    notifyListeners();
  }

  /// Slow deferred init: push registration + RevenueCat login.
  /// Call after UI is visible.
  Future<void> deferredInit() async {
    _canBindUserServices = true;
    if (_user != null) {
      await _bindServicesForUser(_user!.id);
    }
  }

  Future<void> signInWithGoogle() async {
    _setLoading(true);
    try {
      await _ensureGoogleInit();
      final gsi = GoogleSignIn.instance;

      final account = await gsi.authenticate();
      final auth = account.authentication;
      final idToken = auth.idToken;
      if (idToken == null || idToken.isEmpty) {
        _lastFailure = const AuthFailure(
          'Google sign-in failed. Please try again.',
        );
        return;
      }

      await _supabaseClient.auth.signInWithIdToken(
        provider: OAuthProvider.google,
        idToken: idToken,
      );
      _lastFailure = null;
    } on GoogleSignInException catch (e) {
      _lastFailure = e.code == GoogleSignInExceptionCode.canceled
          ? null
          : const AuthFailure('Google sign-in is unavailable. Please retry.');
    } on AuthException catch (exception) {
      _lastFailure = AuthFailure(exception.message);
    } on SocketException catch (_) {
      _lastFailure = const AuthFailure(
        'Network connection failed. Please check your internet and try again.',
      );
    } on HttpException catch (_) {
      _lastFailure = const AuthFailure(
        'Network connection failed. Please check your internet and try again.',
      );
    } catch (e) {
      final msg = e.toString().toLowerCase();
      if (msg.contains('socket') ||
          msg.contains('connection refused') ||
          msg.contains('network') ||
          msg.contains('timeout')) {
        _lastFailure = const AuthFailure(
          'Network connection failed. Please check your internet and try again.',
        );
      } else {
        _lastFailure = const AuthFailure(
          'Unable to sign in. Please try again.',
        );
      }
    } finally {
      _setLoading(false);
    }
  }

  /// Call before signOut to remove HomeScreen from the widget tree
  /// before the actual auth state change. This prevents the
  /// _dependents.isEmpty assertion in InheritedElement.unmount().
  void prepareSignOut() {
    _signingOut = true;
    notifyListeners();
  }

  Future<void> signOut() async {
    _setLoading(true);
    try {
      try {
        await _pushService.onSignOut();
      } catch (_) {
        // Push cleanup is best-effort — must not block sign-out.
      }

      try {
        await _ensureGoogleInit().timeout(const Duration(seconds: 5));
        await GoogleSignIn.instance.signOut().timeout(
          const Duration(seconds: 5),
        );
      } catch (_) {
        debugPrint('Google sign-out unavailable');
      }
      await _supabaseClient.auth.signOut();
      _lastFailure = null;
    } on AuthException catch (exception) {
      _lastFailure = AuthFailure(exception.message);
    } catch (_) {
      _lastFailure = const AuthFailure('Unable to sign out. Please try again.');
    } finally {
      _signingOut = false;
      _setLoading(false);
    }
  }

  Future<void> _handleAuthState(AuthState data) async {
    final hadUser = _user != null;
    _session = data.session;
    _user = data.session?.user;
    if (_user != null) {
      _signingOut = false;
      if (_canBindUserServices) {
        await _bindServicesForUser(_user!.id);
      }
    } else if (hadUser && !_signingOut) {
      // Only log out if we previously had a signed-in user AND signOut()
      // hasn't already handled cleanup. signOut() sets _signingOut = true
      // before calling auth.signOut(), which triggers this listener.
      try {
        await _pushService.onSignOut();
      } catch (_) {}
      if (_user == null) await _revenueCatController.logOut();
    }
    if (_user == null) {
      _signingOut = false;
      _servicesBoundUserId = null;
    }
    if (!_isDisposed) notifyListeners();
  }

  Future<void> _bindServicesForUser(String userId) async {
    if (_servicesBoundUserId == userId) return;
    _servicesBoundUserId = userId;
    try {
      await Future.wait([
        _pushService.onSignIn(userId).catchError((Object _) {
          debugPrint('Push registration unavailable');
        }),
        _revenueCatController.logIn(userId),
      ]);
    } catch (_) {
      if (_servicesBoundUserId == userId) _servicesBoundUserId = null;
    }
  }

  bool _isDisposed = false;

  void _setLoading(bool value) {
    if (_isDisposed) return;
    _isLoading = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _authSubscription?.cancel();
    super.dispose();
  }
}

class AuthFailure {
  const AuthFailure(this.message);

  final String message;
}
