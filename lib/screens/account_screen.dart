import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_theme.dart';
import '../providers/app_state.dart';

/// Sign-up / sign-in forms for the optional accounts feature.
///
/// This screen is only reachable when accounts were configured at
/// build time (ACCOUNTS_URL) — the Profile account section that links
/// here does not exist otherwise. Signing in is never required: every
/// feature of the app works signed out, and this screen says so.
class AccountScreen extends StatefulWidget {
  const AccountScreen({super.key, this.startWithSignUp = true});

  /// True opens on the sign-up form, false on the sign-in form. The
  /// user can switch between the two in place.
  final bool startWithSignUp;

  @override
  State<AccountScreen> createState() => _AccountScreenState();
}

class _AccountScreenState extends State<AccountScreen> {
  late bool _signUp = widget.startWithSignUp;
  bool _busy = false;
  String? _error;

  final _username = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _email = TextEditingController();

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    _confirm.dispose();
    _email.dispose();
    super.dispose();
  }

  void _switchMode() {
    setState(() {
      _signUp = !_signUp;
      _error = null;
    });
  }

  Future<void> _submit() async {
    final username = _username.text.trim();
    final password = _password.text;
    String? localError;
    if (username.isEmpty) {
      localError = 'Enter a username.';
    } else if (password.length < 8) {
      localError = 'Use a password of at least 8 characters.';
    } else if (_signUp && _confirm.text != password) {
      localError = 'The two passwords do not match.';
    }
    if (localError != null) {
      setState(() => _error = localError);
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    final appState = context.read<AppState>();
    final result = _signUp
        ? await appState.signUp(
            username: username,
            password: password,
            email: _email.text,
          )
        : await appState.signIn(username: username, password: password);
    if (!mounted) return;
    if (result.ok) {
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(_signUp
              ? 'Account created. Signed in as ${result.username}.'
              : 'Signed in as ${result.username}.'),
        ),
      );
    } else {
      setState(() {
        _busy = false;
        _error = result.message ?? 'Something went wrong. Try again.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_signUp ? 'Create Account' : 'Sign In')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 40),
        children: [
          Text(
            _signUp
                ? 'Pick a username and password. Your listings stay on '
                    'this device either way — an account is only your '
                    'name for Snap2Sell, today, and your premium if you '
                    'ever upgrade.'
                : 'Welcome back. Sign in with your Snap2Sell username '
                    'and password.',
            style: const TextStyle(color: SnapColors.textMuted, height: 1.45),
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _username,
            autocorrect: false,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(
              labelText: 'Username',
              hintText: '3 to 20 letters, numbers, or underscores',
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _password,
            obscureText: true,
            textInputAction:
                _signUp ? TextInputAction.next : TextInputAction.done,
            onSubmitted: _signUp ? null : (_) => _submit(),
            decoration: const InputDecoration(labelText: 'Password'),
          ),
          if (_signUp) ...[
            const SizedBox(height: 14),
            TextField(
              controller: _confirm,
              obscureText: true,
              textInputAction: TextInputAction.next,
              decoration:
                  const InputDecoration(labelText: 'Confirm password'),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _email,
              autocorrect: false,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              decoration: const InputDecoration(
                labelText: 'Email (optional)',
                hintText: 'Only used if you ever need account help',
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 16),
            Text(
              _error!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          const SizedBox(height: 24),
          ElevatedButton(
            onPressed: _busy ? null : _submit,
            child: Text(_busy
                ? 'Please wait…'
                : _signUp
                    ? 'Sign Up'
                    : 'Sign In'),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _busy ? null : _switchMode,
            child: Text(_signUp
                ? 'Already have an account? Sign in'
                : 'New to Snap2Sell? Create an account'),
          ),
        ],
      ),
    );
  }
}
