use serde_json::{json, Value};
use std::collections::HashMap;
use tsclientlib::{
    data::Connection as BookState,
    events::{Event, PropertyId, PropertyValue},
    ChannelId, ClientId, MessageHandle, MessageTarget, Reason,
};

pub(crate) struct PendingChat {
    pub text: String,
    pub channel: u64,
    pub nickname: String,
    pub own: u16,
    pub scope: String,
    pub target_client: u16,
}

#[derive(Default)]
pub(crate) struct ChatDelivery {
    pending: HashMap<MessageHandle, PendingChat>,
}

impl ChatDelivery {
    pub fn track(&mut self, handle: MessageHandle, chat: PendingChat) {
        self.pending.insert(handle, chat);
    }

    pub fn clear(&mut self) {
        self.pending.clear();
    }

    pub fn complete(&mut self, handle: MessageHandle, succeeded: bool) -> Option<Value> {
        let chat = self.pending.remove(&handle)?;
        succeeded.then(|| {
            json!({
                "type": "chat",
                "sender": chat.nickname,
                "client": chat.own,
                "peer": chat.target_client,
                "text": chat.text,
                "channel": chat.channel,
                "scope": chat.scope,
                "outgoing": true
            })
        })
    }
}

pub(crate) fn notification(event: &Event, own: Option<ClientId>, channel: u64) -> Option<Value> {
    let Event::Message {
        target,
        invoker,
        message,
    } = event
    else {
        return None;
    };
    let outgoing = own == Some(invoker.id);
    if outgoing && (*target == MessageTarget::Channel || *target == MessageTarget::Server) {
        return None;
    }
    let (scope, peer) = match *target {
        MessageTarget::Channel => ("channel", 0),
        MessageTarget::Server => ("server", 0),
        MessageTarget::Client(id) => ("private", id.0),
        MessageTarget::Poke(id) => ("poke", id.0),
    };
    Some(json!({
        "type": "chat",
        "sender": invoker.name,
        "client": invoker.id.0,
        "peer": peer,
        "text": message,
        "channel": channel,
        "scope": scope,
        "outgoing": outgoing
    }))
}

/// Convert bookkeeping events into classic TS3 sound-pack keys and info-log lines.
pub(crate) fn sound_and_log(
    event: &Event,
    state: &BookState,
    prev_own_channel: ChannelId,
) -> Vec<Value> {
    let mut out = Vec::new();
    let own = state.own_client;
    let cur_channel = state
        .clients
        .get(&own)
        .map(|c| c.channel)
        .unwrap_or(prev_own_channel);
    let ch_name = |cid: ChannelId| -> String {
        state
            .channels
            .get(&cid)
            .map(|c| c.name.clone())
            .unwrap_or_else(|| format!("#{}", cid.0))
    };

    match event {
        Event::Message {
            target, invoker, ..
        } => {
            if invoker.id == own {
                return out;
            }
            let key = match target {
                MessageTarget::Poke(_) => "OTHER_RECEIVED_POKE",
                MessageTarget::Server => "CHAT_RECEIVED_MESSAGE_SERVER",
                MessageTarget::Channel => "CHAT_RECEIVED_MESSAGE_CHANNEL",
                MessageTarget::Client(_) => "CHAT_RECEIVED_MESSAGE_CLIENT",
            };
            out.push(json!({"type": "sound", "event": key}));
        }
        Event::PropertyAdded {
            id: PropertyId::Client(cid),
            extra,
            ..
        } => {
            let Some(client) = state.clients.get(cid) else {
                return out;
            };
            if *cid == own || extra.reason == Some(Reason::None) {
                return out;
            }
            if client.channel == cur_channel {
                out.push(json!({
                    "type": "sound",
                    "event": "CLIENT_CONNECTION_CONNECTED_CURRENT_CHANNEL"
                }));
                out.push(json!({
                    "type": "log",
                    "level": "info",
                    "text": format!("\"{}\" connected to channel \"{}\"", client.name, ch_name(client.channel))
                }));
            }
        }
        Event::PropertyRemoved {
            id: PropertyId::Client(cid),
            old,
            extra,
            ..
        } => {
            if *cid == own {
                return out;
            }
            if let PropertyValue::Client(client) = old {
                if client.channel == cur_channel {
                    let (sound, desc) = match extra.reason {
                        Some(Reason::KickServer) => (
                            "CLIENT_WAS_KICKED_FROM_SERVER_CURRENT_CHANNEL",
                            "was kicked from the server",
                        ),
                        Some(Reason::KickServerBan) => (
                            "CLIENT_WAS_BANNED_CURRENT_CHANNEL",
                            "was banned from the server",
                        ),
                        Some(Reason::LostConnection) => (
                            "CLIENT_CONNECTION_LOST_CONNECTION_CURRENT_CHANNEL",
                            "timed out",
                        ),
                        _ => (
                            "CLIENT_CONNECTION_DISCONNECTED_CURRENT_CHANNEL",
                            "disconnected",
                        ),
                    };
                    out.push(json!({"type": "sound", "event": sound}));
                    out.push(json!({
                        "type": "log",
                        "level": "info",
                        "text": format!("\"{}\" {}", client.name, desc)
                    }));
                }
            }
        }
        Event::PropertyChanged {
            id: PropertyId::ClientChannel(cid),
            old,
            invoker,
            extra,
        } => {
            let PropertyValue::ChannelId(old_ch) = *old else {
                return out;
            };
            let Some(client) = state.clients.get(cid) else {
                return out;
            };
            let new_ch = client.channel;
            if old_ch == new_ch {
                return out;
            }
            if *cid == own {
                let (sound, verb) = match extra.reason {
                    Some(Reason::KickChannel) => (
                        "YOU_WERE_KICKED_FROM_CHANNEL",
                        format!("You were kicked from channel \"{}\"", ch_name(old_ch)),
                    ),
                    Some(Reason::Moved) => (
                        "YOU_WERE_MOVED_TO_DIFFERENT_CHANNEL",
                        format!("You were moved to channel \"{}\"", ch_name(new_ch)),
                    ),
                    _ => (
                        "YOU_SWITCHED_CHANNEL",
                        format!("You switched from channel \"{}\" to \"{}\"", ch_name(old_ch), ch_name(new_ch)),
                    ),
                };
                out.push(json!({"type": "sound", "event": sound}));
                out.push(json!({"type": "log", "level": "info", "text": verb}));
            } else {
                let is_kick = extra.reason == Some(Reason::KickChannel);
                let is_move = extra.reason == Some(Reason::Moved) || invoker.is_some();
                if new_ch == cur_channel {
                    let sound = if is_kick {
                        "CLIENT_WAS_KICKED_FROM_CHANNEL_TO_CURRENT_CHANNEL_APPEARS"
                    } else if is_move {
                        "CLIENT_MOVED_TO_CURRENT_CHANNEL_APPEARS"
                    } else {
                        "CLIENT_SWITCHED_TO_CURRENT_CHANNEL_APPEARS"
                    };
                    out.push(json!({"type": "sound", "event": sound}));
                    out.push(json!({
                        "type": "log",
                        "level": "info",
                        "text": format!("\"{}\" switched from channel \"{}\" to \"{}\"", client.name, ch_name(old_ch), ch_name(new_ch))
                    }));
                } else if old_ch == cur_channel {
                    let sound = if is_kick {
                        "CLIENT_WAS_KICKED_FROM_CHANNEL_FROM_CURRENT_CHANNEL_DISAPPEARS"
                    } else if is_move {
                        "CLIENT_MOVED_FROM_CURRENT_CHANNEL_DISAPPEARS"
                    } else {
                        "CLIENT_SWITCHED_FROM_CURRENT_CHANNEL_DISAPPEARS"
                    };
                    out.push(json!({"type": "sound", "event": sound}));
                    out.push(json!({
                        "type": "log",
                        "level": "info",
                        "text": format!("\"{}\" switched from channel \"{}\" to \"{}\"", client.name, ch_name(old_ch), ch_name(new_ch))
                    }));
                }
            }
        }
        Event::PropertyChanged {
            id: PropertyId::ClientIsRecording(cid),
            ..
        } => {
            if let Some(client) = state.clients.get(cid) {
                if client.channel == cur_channel {
                    out.push(json!({
                        "type": "sound",
                        "event": if client.is_recording { "CLIENT_RECORDING_START" } else { "CLIENT_RECORDING_STOP" }
                    }));
                }
            }
        }
        _ => {}
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use tsclientlib::Invoker;

    const OWN: ClientId = ClientId(7);
    const CHANNEL: u64 = 42;

    fn pending() -> PendingChat {
        PendingChat {
            text: "同一句话".into(),
            channel: CHANNEL,
            nickname: "测试用户".into(),
            own: OWN.0,
            scope: "channel".into(),
            target_client: 0,
        }
    }

    fn incoming(sender: ClientId, target: MessageTarget) -> Event {
        Event::Message {
            target,
            invoker: Invoker {
                name: "测试用户".into(),
                id: sender,
                uid: None,
            },
            message: "同一句话".into(),
        }
    }

    #[test]
    fn own_channel_message_appears_once_in_either_echo_ack_order() {
        for echo_first in [true, false] {
            let mut delivery = ChatDelivery::default();
            delivery.track(MessageHandle(1), pending());
            let mut displayed = Vec::new();
            if echo_first {
                displayed.extend(notification(
                    &incoming(OWN, MessageTarget::Channel),
                    Some(OWN),
                    CHANNEL,
                ));
            }
            displayed.extend(delivery.complete(MessageHandle(1), true));
            if !echo_first {
                displayed.extend(notification(
                    &incoming(OWN, MessageTarget::Channel),
                    Some(OWN),
                    CHANNEL,
                ));
            }
            assert_eq!(displayed.len(), 1, "echo_first={echo_first}");
            assert_eq!(displayed[0]["text"], "同一句话");
            assert_eq!(displayed[0]["channel"], CHANNEL);
            assert_eq!(displayed[0]["outgoing"], true);
        }
    }

    #[test]
    fn rejected_and_abandoned_sends_do_not_display() {
        let mut delivery = ChatDelivery::default();
        delivery.track(MessageHandle(1), pending());
        assert!(delivery.complete(MessageHandle(1), false).is_none());
        assert!(delivery.complete(MessageHandle(1), true).is_none());
        delivery.track(MessageHandle(2), pending());
        delivery.clear();
        assert!(delivery.complete(MessageHandle(2), true).is_none());
    }
}
