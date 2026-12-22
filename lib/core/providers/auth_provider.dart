/// AuthProvider — wraps FirebaseAuth and exposes auth state to the UI layer.
library;

import 'dart:async';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AuthProvider extends ChangeNotifier {
  final FirebaseAuth? _auth;
  final GoogleSignIn? _googleSignIn;
  StreamSubscription<User?>? _sub;
  Timer? _timeoutTimer;

  User? _user;
  bool _isChecked = false;
  bool _signingOut = false;
  bool _disposed = false;
  bool _hasSeenOnboarding = false;
  // ⚠️ DEMO flavor: true when bypassed via local flag (no Firebase call needed)
  bool _demoAuthenticated = false;

  // When true, signInWithGoogle() bypasses the real Google picker and sets
  // _demoAuthenticated locally. Set by main_demo.dart (demo flavor).
  // When false (live flavor), real Firebase Google Sign-In is used.
  final bool _isDemo;

  AuthProvider({
    FirebaseAuth? auth,
    GoogleSignIn? googleSignIn,
    bool hasSeenOnboarding = false,
    bool isDemo = false,
  }) : _auth = isDemo ? null : auth ?? FirebaseAuth.instance,
       _googleSignIn = isDemo ? null : googleSignIn ?? GoogleSignIn(),
       _hasSeenOnboarding = hasSeenOnboarding,
       _isDemo = isDemo {
    if (_isDemo) {
      _isChecked = true;
      return;
    }
    _timeoutTimer = Timer(const Duration(seconds: 2), () {
      if (!_isChecked) {
        _isChecked = true;
        notifyListeners();
      }
    });

    _sub = _auth!.authStateChanges().listen((user) {
      _user = user;
      _isChecked = true;
      _timeoutTimer?.cancel();
      notifyListeners();
    });
  }

  bool get isDemo => _isDemo;
  bool get isAuthenticated =>
      !_signingOut && (_user != null || _demoAuthenticated);
  bool get isSigningOut => _signingOut;
  bool get isChecked => _isChecked;
  bool get hasSeenOnboarding => _hasSeenOnboarding;
  User? get currentUser => _user;

  Future<void> completeOnboarding() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(
      _isDemo ? 'onboarding_done_demo' : 'onboarding_done',
      true,
    );
    _hasSeenOnboarding = true;
    notifyListeners();
  }

  // ── Google Sign-In ──────────────────────────────────────────────────────────────────

  /// Opens the Google account picker, exchanges tokens with Firebase Auth.
  ///
  /// DEMO flavor  (_isDemo = true):
  ///   Skips the Google picker entirely — flips _demoAuthenticated locally.
  ///   No network call, no Firebase console config needed, zero credentials.
  ///   isAuthenticated becomes true → GoRouter redirects to /dashboard.
  ///
  /// LIVE flavor  (_isDemo = false):
  ///   Runs the full Google Sign-In → Firebase credential exchange flow.
  ///   Real uid is established — SyncEngine writes to Firestore.
  Future<void> signInWithGoogle() async {
    if (_signingOut) throw StateError('Sign-out is still in progress');
    if (_isDemo) {
      // Demo flavor: bypass Google picker, use local flag only.
      _demoAuthenticated = true;
      _isChecked = true;
      notifyListeners();
      return;
    }

    // Trigger the Google authentication flow
    final GoogleSignInAccount? googleUser = await _googleSignIn!.signIn();
    if (googleUser == null) {
      // User dismissed the picker — not an error
      return;
    }

    // Obtain auth details from the Google sign-in request
    final GoogleSignInAuthentication googleAuth =
        await googleUser.authentication;

    // Create a Firebase credential from the Google tokens
    final OAuthCredential credential = GoogleAuthProvider.credential(
      accessToken: googleAuth.accessToken,
      idToken: googleAuth.idToken,
    );

    // Sign in to Firebase with the Google credential
    await _auth!.signInWithCredential(credential);
  }

  // ── Sign Out ─────────────────────────────────────────────────────────────────────

  Future<void> signOut() async {
    // Reset demo flag first so isAuthenticated becomes false immediately
    _demoAuthenticated = false;
    if (_isDemo) {
      notifyListeners();
      return;
    }
    if (_signingOut) return;
    _signingOut = true;
    notifyListeners(); // revoke active account before awaiting either SDK
    try {
      await Future.wait([_auth!.signOut(), _googleSignIn!.signOut()]);
    } finally {
      _user = _auth!.currentUser;
      _signingOut = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timeoutTimer?.cancel();
    _sub?.cancel();
    super.dispose();
  }
}
