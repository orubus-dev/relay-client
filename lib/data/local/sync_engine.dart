import 'dart:convert';

import 'package:realtime_client/realtime_client.dart';
import 'package:supabase/supabase.dart';

import '../api/relay_api.dart';
import '../crypto/e2ee_service.dart';
import 'local_db.dart';
import 'sync_values.dart';

/// Cursor-based sync: the device database is the source of truth; the network
/// only contributes NEW messages (first open pulls history once, after that
/// only rows newer than the cursor, plus realtime INSERTs).
class SyncEngine {
  final Map<String, int> _resetCooldownUntil = {};
  final Set<String> _deadMemo = {};
  final RelayApi api;
  final LocalDb db;
  RealtimeChannel? _notifChannel;

  SyncEngine({required this.api, required this.db});

  /// Pull chats + their newest messages into the local db.
  Future<void> bootstrap() async {
    final me = api.myProfileId;
    if (me == null) return;
    final chats = await api.fetchChats();
    for (final c in chats) {
      final conv = (c['conversation'] as Map<String, dynamic>?) ?? {};
      db.upsertChat({
        'id': c['id'],
        'name': conv['name'],
        'type': conv['conversation_type'] ?? conv['type'],
        'avatar_url': conv['avatar_url'],
        'last_message_text': conv['last_message_preview'],
        'last_message_at': conv['last_message_at']?.toString(),
        'last_message_sender_id': conv['last_message_sender_id'],
        'unread_count': c['unread_count'] ?? 0,
        'request_status': c['request_status'],
        'is_pinned': c['is_pinned'] ?? false,
        'updated_at': conv['updated_at']?.toString(),
      });
    }
  }

  /// Persist the SENDER's own plaintext right after a successful send (the
  /// RPC row carries the real id/created_at). The wire only ever carries the
  /// peer-sealed envelope — there is no self entry in the fanout — so without
  /// this local echo your own messages could never come back readable.
  Future<void> persistOwnMessage(String conversationId, String plaintextPayload, String type, Map<String, dynamic>? rpcRow) async {
    final me = api.myProfileId;
    if (me == null) return;
    String content;
    String? mediaUrl;
    String? mediaKey;
    String? mime;
    String? fileName;
    String? replyToId;
    String? replyToName;
    String? replyToContent;
    int? durationSeconds;
    try {
      final payload = jsonDecode(plaintextPayload) as Map<String, dynamic>;
      final kind = payload['k'];
      if (kind == 't' || kind == 's') {
        content = (payload['t'] ?? '') as String;
      } else if (kind == 'm') {
        content = type == 'image' ? 'Photo' : type == 'voice_note' ? 'Voice note' : 'Attachment';
        mediaUrl = (payload['u']) as String?;
        mediaKey = payload['key'] as String?;
        mime = payload['mime'] as String?;
        fileName = (payload['name']) as String?;
        final dur = payload['dur'];
        if (dur is int) durationSeconds = dur;
        if (dur is String) durationSeconds = int.tryParse(dur);
      } else if (kind == 'r') {
        return; // reset control message — never stored
      } else {
        content = '';
      }
      replyToId = payload['r'] as String?;
      replyToName = payload['rn'] as String?;
      replyToContent = payload['rt'] as String?;
    } catch (_) {
      content = plaintextPayload;
    }
    final id = (rpcRow?['id'] ?? '') as String;
    if (id.isEmpty) return; // no row — nothing to echo against
    db.insertMessages([
      {
        'id': id,
        'chat_id': conversationId,
        'sender_id': me,
        'sender_name': rpcRow?['sender_name'],
        'sender_avatar': rpcRow?['sender_avatar'],
        'type': (rpcRow?['message_type'] ?? type) as String,
        'content': content,
        'media_url': mediaUrl ?? rpcRow?['media_url'] as String?,
        'media_key': mediaKey,
        'mime_type': mime,
        'file_name': fileName ?? rpcRow?['file_name'] as String?,
        'duration_seconds': durationSeconds,
        'reply_to_id': replyToId ?? rpcRow?['reply_to_message_id'] as String?,
        'reply_to_name': replyToName,
        'reply_to_content': replyToContent,
        'delivery_state': 'sent',
        'is_edited': false,
        'is_deleted': false,
        'created_at': (rpcRow?['created_at'] ?? DateTime.now().toUtc().toIso8601String()) as String,
      }
    ]);
  }

  /// Fetch only NEW messages for a conversation into the local db.
  /// Decrypts ratchet envelopes before persisting — plaintext at rest stays
  /// device-local; the network never carried it.
  Future<int> syncMessages(String conversationId, {bool fullHistory = false}) async {
    final me = api.myProfileId;
    if (me == null) return 0;
    final cursor = db.cursorFor(conversationId);
    final rows = await api.fetchMessages(conversationId, limit: fullHistory || !cursor.historyLoaded ? 200 : 60);

    final fresh = <Map<String, Object?>>[];
    final since = syncInstant(cursor.lastSyncedAt);
    DateTime? newestAt = since;
    for (final r in rows) {
      // server JSON is parsed defensively — a single malformed row (null or
      // non-String column) must never throw out of the sync loop and kill
      // the chat; toString() never throws on a non-null dynamic
      final createdAt = syncText(r['created_at']);
      final instant = syncInstant(createdAt);
      final messageId = syncText(r['id']);
      if (instant == null || messageId == null || messageId.isEmpty) continue;
      if (!fullHistory && since != null && !instant.isAfter(since)) {
        continue; // already stored — only NEW messages cross the wire
      }
      final senderId = r['sender_id']?.toString() ?? '';
      final type = r['message_type']?.toString() ?? 'text';
      final rawContent = r['content']?.toString() ?? '';
      String content = rawContent;
      String? mediaUrl = syncText(r['media_url']);
      String? mediaKey;
      String? mime;
      String? fileName = syncText(r['file_name']);
      String? replyToId;
      String? replyToName;
      String? replyToContent;
      int? durationSeconds;

      // Own rows carry envelopes sealed to the PEER — there is no self entry
      // in the fanout, so they can only come back readable via the local echo
      // written by persistOwnMessage (INSERT OR IGNORE keeps it). Never feed
      // own rows through peer-session decrypt, and never fire a self-addressed
      // session reset because of them.
      if (senderId == me) {
        content = rawContent.isEmpty
            ? (type == 'image'
                ? 'Photo'
                : type == 'voice_note'
                    ? 'Voice note'
                    : 'Sent from another device')
            : 'Sent from another device';
        if (rawContent.isNotEmpty) {
          // locally-echoed row already exists — INSERT OR IGNORE keeps it
          continue;
        }
      } else if (rawContent.isNotEmpty && (api.e2ee.isEnvelope(rawContent) || api.e2ee.isFanout(rawContent))) {
        try {
          final payloadJson = await api.e2ee.decryptAny(me, conversationId, senderId, rawContent);
          if (payloadJson == null) {
            content = '🔒 Encrypted message';
          } else {
            final payload = jsonDecode(payloadJson) as Map<String, dynamic>;
            final kind = payload['k'];
            if (kind == 'r') {
              // Session-reset control message — protocol plumbing, never stored.
              continue;
            }
            if (kind == 't' || kind == 's') {
              content = (payload['t'] ?? '') as String;
            } else if (kind == 'm') {
              content = type == 'image' ? 'Photo' : type == 'voice_note' ? 'Voice note' : 'Attachment';
              mediaUrl = (payload['u'] ?? mediaUrl) as String?;
              mediaKey = payload['key'] as String?;
              mime = payload['mime'] as String?;
              fileName = (payload['name'] ?? fileName) as String?;
              final dur = payload['dur'];
              if (dur is int) durationSeconds = dur;
              if (dur is String) durationSeconds = int.tryParse(dur);
            }
            // reply metadata rides inside the encrypted payload (r=id, rn=name, rt=snippet)
            replyToId = payload['r'] as String?;
            replyToName = payload['rn'] as String?;
            replyToContent = payload['rt'] as String?;
          }
        } on RelaySessionDead {
          content = '🔒 Encrypted message (cannot decrypt on this device)';
          // Session-reset protocol with a dead-letter memo: a message that can
          // never decrypt triggers a reset AT MOST ONCE — re-firing on every
          // sync would delete the just-converged session endlessly.
          final mid = messageId;
          if (mid.isNotEmpty && !_deadMemo.contains(mid)) {
            _deadMemo.add(mid);
            final cooldownKey = '$conversationId:$senderId';
            final now = DateTime.now().millisecondsSinceEpoch;
            final last = _resetCooldownUntil[cooldownKey] ?? 0;
            if (now >= last) {
              _resetCooldownUntil[cooldownKey] = now + 45000;
              try {
                final wire = await api.e2ee.buildSessionResetWire(me, conversationId, senderId);
                await api.sendWireRaw(conversationId, senderId, wire);
              } catch (_) {/* retried after cooldown */}
            }
          }
        } catch (_) {
          content = '🔒 Encrypted message (cannot decrypt on this device)';
        }
      }

      fresh.add({
        'id': r['id'],
        'chat_id': conversationId,
        'sender_id': senderId,
        'sender_name': r['sender_name'],
        'sender_avatar': r['sender_avatar'],
        'type': type,
        'content': content,
        'media_url': mediaUrl,
        'media_key': mediaKey,
        'mime_type': mime,
        'file_name': fileName,
        'duration_seconds': durationSeconds,
        'reply_to_id': replyToId ?? r['reply_to_message_id'],
        'reply_to_name': replyToName,
        'reply_to_content': replyToContent,
        'delivery_state': r['send_status'] ?? 'sent',
        'is_edited': r['is_edited'] ?? false,
        'is_deleted': r['is_deleted'] ?? false,
        'created_at': createdAt,
      });
      if (newestAt == null || instant.isAfter(newestAt)) newestAt = instant;
    }

    var inserted = 0;
    if (fresh.isNotEmpty) inserted = db.insertMessages(fresh);
    db.saveCursor(conversationId, lastSyncedAt: newestAt?.toIso8601String(), historyLoaded: true);
    return inserted;
  }

  /// Handle one realtime INSERT row (fetch-then-decrypt is unnecessary — the
  /// row already carries the envelope; decrypt + persist + let UI read local).
  Future<void> ingestRealtimeRow(Map<String, dynamic> row) async {
    final conversationId = row['conversation_id'] as String?;
    if (conversationId == null) return;
    await syncMessages(conversationId);
  }

  void subscribeNotificationsRealtime(void Function() onChange) {
    final me = api.myProfileId;
    if (me == null) return;
    _notifChannel?.unsubscribe();
    _notifChannel = api.subscribeNotifications(me, onChange);
  }
}
