import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_theme.dart';
import '../models/item.dart';
import '../providers/app_state.dart';
import '../services/app_version.dart';
import '../widgets/capture_helpers.dart';
import 'account_screen.dart';
import 'payment_methods_screen.dart';
import 'premium_screen.dart';

/// Step 7: profile — account, payment methods, past listings, help.
class ProfileScreen extends StatelessWidget {
  const ProfileScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();
    final posted =
        appState.items.where((i) => i.status == ListingStatus.posted).length;
    final sold =
        appState.items.where((i) => i.status == ListingStatus.sold).length;

    return Scaffold(
      appBar: AppBar(title: const Text('Profile')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 100),
        children: [
          const Card(
            child: Padding(
              padding: EdgeInsets.all(20),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 32,
                    backgroundColor: SnapColors.primaryLight,
                    child: Icon(Icons.person_rounded,
                        size: 36, color: SnapColors.primary),
                  ),
                  SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Guest Seller',
                          style: TextStyle(
                            fontSize: 19,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        SizedBox(height: 4),
                        Text(
                          'Sign in to sync listings across devices',
                          style: TextStyle(
                            color: SnapColors.textMuted,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  _Stat(value: '${appState.items.length}', label: 'Listings'),
                  _Stat(value: '$posted', label: 'Posted'),
                  _Stat(value: '$sold', label: 'Sold'),
                  _Stat(
                    value:
                        '\$${appState.estimatedInventoryValue.toStringAsFixed(0)}',
                    label: 'Inventory',
                  ),
                ],
              ),
            ),
          ),
          // Accounts: this whole section exists ONLY when an accounts
          // endpoint was configured at build time (ACCOUNTS_URL). In
          // the default build there is no account UI anywhere — see
          // services/account_service.dart.
          if (appState.accountsConfigured) ...[
            _AccountSection(appState: appState),
            const SizedBox(height: 16),
          ],
          Card(
            child: Column(
              children: [
                // Store billing: this tile (and the premium screen
                // behind it) exists ONLY when paid products were
                // configured at build time. In the default build there
                // is no purchase UI anywhere — see
                // docs/store-billing.md.
                if (appState.billingConfigured) ...[
                  _Tile(
                    icon: Icons.workspace_premium_rounded,
                    title: 'Premium',
                    subtitle: appState.hasPremiumEntitlement
                        ? 'Active on this device'
                        : 'Optional paid upgrade',
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const PremiumScreen(),
                      ),
                    ),
                  ),
                  const Divider(height: 1, indent: 16, endIndent: 16),
                ],
                _Tile(
                  icon: Icons.payments_rounded,
                  title: 'Payment Methods',
                  subtitle: appState.hasPayoutPrefs
                      ? (appState.payoutEmail.isNotEmpty
                          ? appState.payoutEmail
                          : 'Payout details saved')
                      : 'Add payout accounts for sold items',
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const PaymentMethodsScreen(),
                    ),
                  ),
                ),
                const Divider(height: 1, indent: 16, endIndent: 16),
                _Tile(
                  icon: Icons.history_rounded,
                  title: 'Past Listings',
                  subtitle: '${appState.items.length} in your library',
                  onTap: () =>
                      showComingSoon(context, 'The full listings archive'),
                ),
                const Divider(height: 1, indent: 16, endIndent: 16),
                _Tile(
                  icon: Icons.help_outline_rounded,
                  title: 'Help & Support',
                  subtitle: 'FAQs and contact us',
                  onTap: () => _showHelp(context),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          // The version is read from the package at runtime so this
          // label can never go stale again (it hardcoded v0.1.0 while
          // the package was already 0.1.1). Falls back to the old
          // static text if the lookup fails.
          Center(
            child: FutureBuilder<String>(
              future: AppVersion.footerLabel(),
              initialData: AppVersion.fallbackFooterLabel,
              builder: (context, snapshot) => Text(
                snapshot.data ?? AppVersion.fallbackFooterLabel,
                style: TextStyle(
                  color: SnapColors.textMuted.withValues(alpha: 0.8),
                  fontSize: 12,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _showHelp(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Help & Support'),
        content: const Text(
          'How it works:\n\n'
          '1. Snap a photo of your item.\n'
          '2. AI identifies it, grades the condition and suggests a price.\n'
          '3. Review and edit the listing.\n'
          '4. Tick your marketplaces and tap Post Listing — your share '
          'sheet opens with the photo and text ready.\n\n'
          'Questions? Email support@zoomindustries.ca',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}

/// The Profile account section (accounts-configured builds only).
///
/// Signed out: a Sign Up button and a Sign In option. Signed in: the
/// username, Sign Out, and Delete Account behind a password
/// confirmation dialog. The app remains fully usable signed out, and
/// the section says so — an account is an identity, never a gate.
class _AccountSection extends StatelessWidget {
  const _AccountSection({required this.appState});

  final AppState appState;

  @override
  Widget build(BuildContext context) {
    final username = appState.accountUsername;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.account_circle_rounded,
                    color: SnapColors.primary, size: 22),
                SizedBox(width: 8),
                Text(
                  'Account',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (username == null) ...[
              const Text(
                'Create an account or sign in. Your listings stay on '
                'this device either way — the app works fully signed out.',
                style: TextStyle(color: SnapColors.textMuted, height: 1.45),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              const AccountScreen(startWithSignUp: true),
                        ),
                      ),
                      child: const Text('Sign Up'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              const AccountScreen(startWithSignUp: false),
                        ),
                      ),
                      child: const Text('Sign In'),
                    ),
                  ),
                ],
              ),
            ] else ...[
              Text(
                'Signed in as $username',
                style:
                    const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 16),
              OutlinedButton(
                onPressed: () async {
                  await appState.signOutAccount();
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Signed out.')),
                    );
                  }
                },
                child: const Text('Sign Out'),
              ),
              const SizedBox(height: 4),
              TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => const _DeleteAccountDialog(),
                ),
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                child: const Text('Delete Account'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Delete-account confirmation: explains that deletion is permanent
/// and requires the account password (the server re-verifies it).
/// Listings on the device are not deleted — they were never the
/// server's.
class _DeleteAccountDialog extends StatefulWidget {
  const _DeleteAccountDialog();

  @override
  State<_DeleteAccountDialog> createState() => _DeleteAccountDialogState();
}

class _DeleteAccountDialogState extends State<_DeleteAccountDialog> {
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _delete() async {
    if (_password.text.isEmpty) {
      setState(() => _error = 'Enter your password to confirm.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final result =
        await context.read<AppState>().deleteAccount(password: _password.text);
    if (!mounted) return;
    if (result.ok) {
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Account deleted.')),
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
    return AlertDialog(
      title: const Text('Delete Account'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'This permanently deletes your Snap2Sell account. It '
            'cannot be undone, and the username is released for anyone '
            'to register. Your listings on this device are not '
            'deleted.',
            style: TextStyle(height: 1.45),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _password,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'Password'),
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: _busy ? null : _delete,
          style: TextButton.styleFrom(
            foregroundColor: Theme.of(context).colorScheme.error,
          ),
          child: Text(_busy ? 'Deleting…' : 'Delete Account'),
        ),
      ],
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.value, required this.label});
  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          value,
          style: const TextStyle(
            fontSize: 19,
            fontWeight: FontWeight.w800,
            color: SnapColors.primary,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: const TextStyle(
            color: SnapColors.textMuted,
            fontSize: 12,
          ),
        ),
      ],
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: SnapColors.primaryLight,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Icon(icon, color: SnapColors.primary, size: 22),
      ),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle,
          style: const TextStyle(color: SnapColors.textMuted, fontSize: 13)),
      trailing:
          const Icon(Icons.chevron_right_rounded, color: SnapColors.textMuted),
      onTap: onTap,
    );
  }
}
