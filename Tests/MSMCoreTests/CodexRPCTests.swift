import Foundation
@testable import MSMCore
import Testing

struct CodexRPCTests {
    /// 假服务只读写自己的标准流，断言失败会关闭管道，让测试立即失败。
    private func server(_ fixture: Fixture, _ script: String) throws -> AIConfig {
        let source = #"""
        #!/usr/bin/python3 -I
        import json, os, sys, time
        def send(**message):
            print(json.dumps(message, ensure_ascii=False), flush=True)
        def read(method):
            message = json.loads(input())
            assert message['method'] == method
            return message.get('id'), message.get('params', {})
        def reply(i, **result):
            send(id=i, result=result)
        def event(method, **params):
            send(method=method, params=dict(threadId='t', **params))
        assert sys.argv[1:] == ['app-server', '--listen', 'stdio://']
        i, p = read('initialize')
        assert p['clientInfo']['name']
        reply(i, userAgent='offline')
        assert read('initialized')[0] is None
        """# + "\n" + script
        let path = try fixture.write("fake codex", bytes: 0, content: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        return AIConfig(backend: .codexRPC, command: path, arguments: ["app-server", "--listen", "stdio://"],
                        model: "", timeoutSeconds: 10)
    }

    @Test func discoversVisibleModelsAcrossPages() async throws {
        let fixture = try Fixture()
        var config = try server(fixture, #"""
        i, p = read('model/list')
        assert not p.get('includeHidden') and not p.get('cursor')
        reply(i, data=[dict(id='m', supportedReasoningEfforts=[dict(reasoningEffort=e) for e in ['low','high']]),
                       dict(id='hidden', hidden=True)], nextCursor='p2')
        i, p = read('model/list')
        assert p['cursor'] == 'p2'
        reply(i, data=[dict(id='other', supportedReasoningEfforts=[])], nextCursor=None)
        """#)
        config.arguments = []
        let result = try await CodexRPC.choices(config: config, workDirectory: fixture.dataDir)
        #expect(result == ["m": ["low", "high"], "other": []])
    }

    private let thread = #"""
    i, p = read('thread/start')
    assert p['ephemeral'] and p['sandbox'] == 'read-only' and p['approvalPolicy'] == 'never'
    assert os.path.samefile(p['cwd'], os.getcwd())
    reply(i, thread=dict(id='t', ephemeral=True), sandbox=dict(type='readOnly'), approvalPolicy='never')
    j, turn = read('turn/start')
    assert turn['threadId'] == 't' and turn['approvalPolicy'] == 'never'
    assert turn['sandboxPolicy'] == dict(type='readOnly', networkAccess=False)
    """# + "\n"

    @Test func returnsFinalAnswerOnlyAndDeclinesApprovals() async throws {
        let fixture = try Fixture()
        var config = try server(fixture, thread + #"""
        assert p['model'] == 'm' and turn['effort'] == 'high'
        assert turn['input'][0]['text'] == '问题\n"test"'
        send(id=j, method='item/commandExecution/requestApproval', params={})
        assert json.loads(input()) == dict(id=j, result=dict(decision='decline'))
        event('item/agentMessage/delta', turnId='a', itemId='1', delta='进度')
        reply(j, turn=dict(id='a', status='inProgress'))
        event('item/completed', turnId='a', item=dict(type='agentMessage', phase='commentary', text='进度'))
        event('item/agentMessage/delta', turnId='a', itemId='2', delta='答')
        event('item/completed', turnId='a', item=dict(type='agentMessage', phase='final_answer', text='答案'))
        event('item/completed', turnId='other', item=dict(type='agentMessage', text='别的回答'))
        event('turn/completed', turn=dict(id='a', status='completed', items=[]))
        """#)
        config.model = "m"
        config.effort = "high"
        let text = try await CodexRPC.complete("问题\n\"test\"", config: config, workDirectory: fixture.root)
        #expect(text == "答案")
    }

    @Test func emptyOverridesUseDefaultsAndEarlyEventsSurvive() async throws {
        let fixture = try Fixture()
        let config = try server(fixture, thread + #"""
        assert 'model' not in p and 'model' not in turn and 'effort' not in turn
        event('item/agentMessage/delta', turnId='a', itemId='1', delta='A')
        reply(j, turn=dict(id='a'))
        event('item/agentMessage/delta', turnId='a', itemId='1', delta='B')
        event('turn/completed', turn=dict(id='a', status='completed'))
        """#)
        let text = try await CodexRPC.complete("test", config: config, workDirectory: fixture.root)
        #expect(text == "AB")
    }

    @Test func rejectsFailedTurnEvenAfterOutput() async throws {
        let fixture = try Fixture()
        let config = try server(fixture, thread + #"""
        reply(j, turn=dict(id='a'))
        event('item/completed', turnId='a', item=dict(type='agentMessage', text='incomplete'))
        event('turn/completed', turn=dict(id='a', status='failed', error=dict(message='offline error')))
        """#)
        do {
            _ = try await CodexRPC.complete("test", config: config, workDirectory: fixture.root)
            Issue.record("不应返回部分回答")
        } catch {
            #expect(error.localizedDescription.contains("offline error"))
        }
    }

    @Test func refusesWritableThreadBeforeSendingPrompt() async throws {
        let fixture = try Fixture()
        let config = try server(fixture, #"""
        i, p = read('thread/start')
        reply(i, thread=dict(id='t'), sandbox=dict(type='workspaceWrite'))
        """#)
        do {
            _ = try await CodexRPC.complete("test", config: config, workDirectory: fixture.root)
            Issue.record("不应接受可写会话")
        } catch {
            #expect(error.localizedDescription.contains("只读"))
        }
    }

    @Test func timeoutStopsSilentServer() async throws {
        let fixture = try Fixture()
        var config = try server(fixture, "time.sleep(15)")
        config.timeoutSeconds = 1
        let start = ContinuousClock.now
        do {
            _ = try await CodexRPC.choices(config: config, workDirectory: fixture.root)
            Issue.record("应当超时")
        } catch {
            #expect(error.localizedDescription.contains("超时"))
            #expect(start.duration(to: .now) < .seconds(5))
        }
    }
}
