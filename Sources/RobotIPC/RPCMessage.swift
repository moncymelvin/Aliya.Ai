import Foundation

/// A validated message, classified into the three things JSON-RPC can actually be.
///
/// `RPCEnvelope` is the permissive wire shape; this is what a peer gets after
/// `MessageValidator` has confirmed the combination of fields is legal. Handlers switch on this,
/// so an envelope with both a `result` and an `error`, or a response with no `id`, can never
/// reach one.
public enum RPCMessage: Sendable, Hashable {
    case request(id: RPCID, method: RobotMethod, params: JSONValue?)
    case notification(method: RobotMethod, params: JSONValue?)
    case success(id: RPCID, result: JSONValue)
    case failure(id: RPCID?, error: RPCError)

    public var id: RPCID? {
        switch self {
        case .request(let id, _, _): return id
        case .notification: return nil
        case .success(let id, _): return id
        case .failure(let id, _): return id
        }
    }

    public var method: RobotMethod? {
        switch self {
        case .request(_, let method, _): return method
        case .notification(_: let method, _): return method
        case .success, .failure: return nil
        }
    }

    public var params: JSONValue? {
        switch self {
        case .request(_, _, let params): return params
        case .notification(_, let params): return params
        case .success, .failure: return nil
        }
    }

    /// True for messages that answer an earlier request.
    public var isResponse: Bool {
        switch self {
        case .success, .failure: return true
        case .request, .notification: return false
        }
    }

    public var envelope: RPCEnvelope {
        switch self {
        case .request(let id, let method, let params):
            return RPCEnvelope(id: id, method: method.rawValue, params: params)
        case .notification(let method, let params):
            return RPCEnvelope(method: method.rawValue, params: params)
        case .success(let id, let result):
            return RPCEnvelope(id: id, result: result)
        case .failure(let id, let error):
            return RPCEnvelope(id: id, error: error)
        }
    }
}
