// Canonical Reddit URL handling and link parsing across all Reddit domains.
// Always emits normal www.reddit.com links while accepting every Reddit domain variant.

const canonicalRedditHost = 'www.reddit.com';

const knownRedditHosts = {
  'reddit.com',
  'www.reddit.com',
  'old.reddit.com',
  'new.reddit.com',
  'np.reddit.com',
  'm.reddit.com',
  'redd.it',
  'www.redd.it',
};

enum RedditTargetKind { subreddit, user, post, share, home }

class RedditTarget {
  final RedditTargetKind kind;
  final String? subreddit;
  final String? username;
  final String? postId;
  final String? shareId;
  final String canonicalUrl;

  const RedditTarget({
    required this.kind,
    required this.canonicalUrl,
    this.subreddit,
    this.username,
    this.postId,
    this.shareId,
  });

  /// Maps this target to a Hobee source string when applicable (e.g. 'r/pics', 'u/alice', 'home').
  String? toSource() => switch (kind) {
        RedditTargetKind.subreddit => subreddit != null ? 'r/$subreddit' : null,
        RedditTargetKind.user => username != null ? 'u/$username' : null,
        RedditTargetKind.home => 'home',
        RedditTargetKind.post || RedditTargetKind.share => null,
      };
}

bool isRedditHost(String host) {
  final h = host.toLowerCase().trim();
  return knownRedditHosts.contains(h) || h.endsWith('.reddit.com');
}

/// Normalizes any Reddit permalink or URL (old/new/np/m/redd.it/relative) to https://www.reddit.com/...
String normalizeRedditUrl(String input) {
  final s = input.trim();
  if (s.isEmpty) return 'https://$canonicalRedditHost/';
  if (s.startsWith('/')) return 'https://$canonicalRedditHost$s';
  final uri = Uri.tryParse(s);
  if (uri == null || !uri.hasScheme) {
    if (s.startsWith('r/') || s.startsWith('u/') || s.startsWith('user/')) {
      return 'https://$canonicalRedditHost/$s';
    }
    return s;
  }
  final host = uri.host.toLowerCase();
  if (host == 'redd.it' || host == 'www.redd.it') {
    final segs = uri.pathSegments.where((p) => p.isNotEmpty).toList();
    if (segs.isNotEmpty) {
      return 'https://$canonicalRedditHost/comments/${segs.first}/';
    }
    return 'https://$canonicalRedditHost/';
  }
  if (isRedditHost(host)) {
    return uri.replace(scheme: 'https', host: canonicalRedditHost).toString();
  }
  return s;
}

/// Parses any Reddit URL or shorthand (r/sub, u/name, reddit.com, www/old/new/np/m.reddit.com, `redd.it/<id>`, `/r/sub/s/<share>`).
RedditTarget? parseRedditLink(String input) {
  final raw = input.trim();
  if (raw.isEmpty) return null;

  // Shorthand inputs: r/pics, /r/pics, u/alice, /u/alice, user/alice
  final subShort = RegExp(r'^/?r/([A-Za-z0-9_]{2,25})/?$').firstMatch(raw);
  if (subShort != null) {
    final sub = subShort.group(1)!;
    return RedditTarget(kind: RedditTargetKind.subreddit, subreddit: sub, canonicalUrl: 'https://$canonicalRedditHost/r/$sub/');
  }
  final userShort = RegExp(r'^/?u(?:ser)?/([A-Za-z0-9_-]{2,30})/?$').firstMatch(raw);
  if (userShort != null) {
    final u = userShort.group(1)!;
    return RedditTarget(kind: RedditTargetKind.user, username: u, canonicalUrl: 'https://$canonicalRedditHost/user/$u/');
  }

  final uri = Uri.tryParse(raw.startsWith('http') ? raw : 'https://$raw');
  if (uri == null || !isRedditHost(uri.host)) return null;
  final host = uri.host.toLowerCase();
  final segs = uri.pathSegments.where((p) => p.isNotEmpty).toList();

  // redd.it/<postId>
  if (host == 'redd.it' || host == 'www.redd.it') {
    if (segs.isEmpty) return const RedditTarget(kind: RedditTargetKind.home, canonicalUrl: 'https://$canonicalRedditHost/');
    final id = segs.first;
    return RedditTarget(
      kind: RedditTargetKind.post,
      postId: id,
      canonicalUrl: 'https://$canonicalRedditHost/comments/$id/',
    );
  }

  if (segs.isEmpty) {
    return const RedditTarget(kind: RedditTargetKind.home, canonicalUrl: 'https://$canonicalRedditHost/');
  }

  // /r/<sub>/s/<shareId> (Reddit mobile share link)
  if (segs.length >= 4 && segs[0].toLowerCase() == 'r' && segs[2].toLowerCase() == 's') {
    final sub = segs[1];
    final shareId = segs[3];
    return RedditTarget(
      kind: RedditTargetKind.share,
      subreddit: sub,
      shareId: shareId,
      canonicalUrl: 'https://$canonicalRedditHost/r/$sub/s/$shareId',
    );
  }

  // /r/<sub>/comments/<id>/...
  if (segs.length >= 4 && segs[0].toLowerCase() == 'r' && segs[2].toLowerCase() == 'comments') {
    final sub = segs[1];
    final id = segs[3];
    return RedditTarget(
      kind: RedditTargetKind.post,
      subreddit: sub,
      postId: id,
      canonicalUrl: 'https://$canonicalRedditHost/r/$sub/comments/$id/',
    );
  }

  // /comments/<id>/...
  if (segs.length >= 2 && segs[0].toLowerCase() == 'comments') {
    final id = segs[1];
    return RedditTarget(
      kind: RedditTargetKind.post,
      postId: id,
      canonicalUrl: 'https://$canonicalRedditHost/comments/$id/',
    );
  }

  // /r/<sub>/...
  if (segs.length >= 2 && segs[0].toLowerCase() == 'r') {
    final sub = segs[1];
    return RedditTarget(
      kind: RedditTargetKind.subreddit,
      subreddit: sub,
      canonicalUrl: 'https://$canonicalRedditHost/r/$sub/',
    );
  }

  // /u/<name> or /user/<name>
  if (segs.length >= 2 && (segs[0].toLowerCase() == 'u' || segs[0].toLowerCase() == 'user')) {
    final user = segs[1];
    return RedditTarget(
      kind: RedditTargetKind.user,
      username: user,
      canonicalUrl: 'https://$canonicalRedditHost/user/$user/',
    );
  }

  return RedditTarget(kind: RedditTargetKind.home, canonicalUrl: normalizeRedditUrl(raw));
}
