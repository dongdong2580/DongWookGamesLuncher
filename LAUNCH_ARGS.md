# 런처 ↔ Unity 6 게임 실행 인터페이스 (v1)

> 위치: `Documents/LAUNCH_ARGS.md` · 대응 manifest: `launch.args_version = 1`

## 1. 원칙

- 런처가 게임 프로세스를 실행하고, 게임은 **런처 없이 단독 실행되면 안내 후 종료**한다 (개발용 `--dev` 예외).
- **비밀값(토큰)은 명령줄 인자에 넣지 않는다.** 프로세스 목록에서 노출되므로 환경변수 또는 IPC로 전달한다.
- 인자 형식은 `--key=value` 로 통일하고, 알 수 없는 인자는 무시한다(하위 호환).
- 인자 버전이 다르면 게임은 `exit code 20` 으로 종료한다.

## 2. 명령줄 인자

| 인자 | 필수 | 값 | 설명 |
| --- | --- | --- | --- |
| `--gp-args-version` | ✅ | `1` | 인터페이스 버전 |
| `--gp-launcher-version` | ✅ | `1.0.0` | 런처 버전 (로그/호환성 확인용) |
| `--gp-mode` | ✅ | `solo` \| `host` \| `join` | 실행 모드 |
| `--gp-user-id` | ✅ | UUID | Supabase `profiles.id` |
| `--gp-nickname` | ✅ | Base64(UTF-8) | 표시 닉네임 (공백/한글 안전) |
| `--gp-game-version` | ✅ | `1.2.0` | 런처가 설치한 게임 버전 (Lobby 버전 비교용) |
| `--gp-protocol-version` | ✅ | 정수 | manifest `multiplayer.protocol_version` |
| `--gp-ipc-pipe` | ✅ | 문자열 | 런처가 만든 Named Pipe 이름 (예: `gp_3f2a9c...`) |
| `--gp-lobby-id` | join 시 | 문자열 | 참가할 Unity Lobby ID |
| `--gp-join-code` | join 시 | 문자열 | Relay 참가 코드 (`invites.join_code`) |
| `--gp-max-players` | host 시 | 정수 | 방 최대 인원 (기본: manifest 값) |
| `--gp-lang` | 선택 | `ko` \| `en` | UI 언어 |
| `--gp-dev` | 선택 | 플래그 | 런처 없이 개발 실행 허용 |

### 환경변수 (비밀값)

| 변수 | 설명 |
| --- | --- |
| `GP_ACCESS_TOKEN` | Supabase access token (게임에서 Supabase 호출이 필요할 때만 사용) |
| `GP_API_URL` | Supabase 프로젝트 URL |
| `GP_API_ANON_KEY` | Supabase anon key (공개 키) |

### 실행 예시

```
Game_A.exe --gp-args-version=1 --gp-launcher-version=1.0.0 --gp-mode=join ^
  --gp-user-id=7b1f6c0e-... --gp-nickname=7ZSM7Iqk7Yq4 --gp-game-version=1.2.0 ^
  --gp-protocol-version=3 --gp-ipc-pipe=gp_3f2a9c1d --gp-lobby-id=AbC123 --gp-join-code=K7Q9XZ
```

## 3. 모드별 동작

| 모드 | 게임 동작 |
| --- | --- |
| `solo` | 네트워크 없이 시작 |
| `host` | Unity Authentication → Lobby 생성 → Relay 할당 → 호스트 시작 → IPC로 `lobby_created` 전송 (런처가 `invites` 생성) |
| `join` | Unity Authentication → `lobby-id`로 Lobby 참가 → `join-code`로 Relay 접속 → 버전/프로토콜 검증 |

참가 전 검증 (실패 시 IPC `error` 전송 후 종료):
1. Lobby 데이터의 `game_version`/`protocol_version` 비교 → 불일치 시 `exit 10`
2. Lobby가 `friends_or_invited` 정책이면 참가자 ID가 호스트 친구이거나 유효한 초대 보유 여부 확인

## 4. IPC (Named Pipe, JSON Lines)

- 파이프 이름: `\\.\pipe\{--gp-ipc-pipe}` · UTF-8, 메시지 1건 = 1줄 JSON
- 모든 메시지: `{"v":1,"type":"...","ts":1766040000, ...}`

### 게임 → 런처

| type | 필드 | 설명 |
| --- | --- | --- |
| `ready` | — | 게임 초기화 완료 |
| `state` | `state`: `menu`/`lobby`/`in_game`, `game_id` | 친구에게 표시할 상태 (`presence` 갱신용) |
| `lobby_created` | `lobby_id`, `join_code`, `max_players` | 호스트가 방 생성 완료 → 런처가 초대 전송 가능 |
| `lobby_closed` | `reason` | 방 종료 |
| `host_migrated` | `new_host_user_id`, `lobby_id`, `join_code` | 호스트 이전 결과 (런처가 presence/초대 정보 갱신) |
| `error` | `code`, `message` | 오류 (런처가 `error_logs`에 기록) |
| `quit` | — | 정상 종료 직전 |

### 런처 → 게임

| type | 필드 | 설명 |
| --- | --- | --- |
| `invite_accepted_ack` | — | (예약) |
| `token_refreshed` | `access_token` | 토큰 갱신 시에만 전달 |
| `shutdown` | `grace_ms` | 정상 종료 요청 (업데이트/로그아웃 등) |

## 5. 종료 코드

| 코드 | 의미 | 런처 동작 |
| --- | --- | --- |
| 0 | 정상 종료 | 상태를 online으로 복구 |
| 1 | 알 수 없는 오류 | 로그 업로드 안내 |
| 10 | 게임/프로토콜 버전 불일치 | 업데이트 필요 안내 |
| 11 | 인증 실패 (토큰/UGS) | 재로그인 유도 |
| 12 | 네트워크 연결 실패 (Lobby/Relay) | 재시도 안내 |
| 13 | 참가 권한 없음 (비친구·초대 없음) | 안내 메시지 |
| 14 | 방이 가득 참 / 존재하지 않음 | 안내 메시지 |
| 20 | 인자 버전 불일치 / 필수 인자 누락 | 런처 업데이트 안내 |
| 21 | 런처 없이 실행됨 | — |

## 6. WPF 런처 측 예시 (C#)

```csharp
public sealed record LaunchRequest(
    string ExePath, string Mode, Guid UserId, string Nickname,
    string GameVersion, int ProtocolVersion,
    string? LobbyId = null, string? JoinCode = null, int? MaxPlayers = null);

public static class GameLauncher
{
    public static Process Start(LaunchRequest r, string accessToken, string apiUrl, string anonKey)
    {
        var pipeName = $"gp_{Guid.NewGuid():N}";
        var nick64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(r.Nickname));

        var args = new List<string>
        {
            "--gp-args-version=1",
            $"--gp-launcher-version={AppInfo.Version}",
            $"--gp-mode={r.Mode}",
            $"--gp-user-id={r.UserId}",
            $"--gp-nickname={nick64}",
            $"--gp-game-version={r.GameVersion}",
            $"--gp-protocol-version={r.ProtocolVersion}",
            $"--gp-ipc-pipe={pipeName}",
        };
        if (r.LobbyId  != null) args.Add($"--gp-lobby-id={r.LobbyId}");
        if (r.JoinCode != null) args.Add($"--gp-join-code={r.JoinCode}");
        if (r.MaxPlayers != null) args.Add($"--gp-max-players={r.MaxPlayers}");

        var psi = new ProcessStartInfo(r.ExePath)
        {
            WorkingDirectory = Path.GetDirectoryName(r.ExePath)!,
            UseShellExecute = false,
        };
        foreach (var a in args) psi.ArgumentList.Add(a);   // 이스케이프 자동 처리
        psi.Environment["GP_ACCESS_TOKEN"] = accessToken;
        psi.Environment["GP_API_URL"] = apiUrl;
        psi.Environment["GP_API_ANON_KEY"] = anonKey;

        var server = new NamedPipeServerStream(pipeName, PipeDirection.InOut, 1,
            PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
        _ = IpcLoop.RunAsync(server);                      // JSON Lines 수신 루프

        var proc = Process.Start(psi)!;
        proc.EnableRaisingEvents = true;
        proc.Exited += (_, _) => ExitHandler.Handle(proc.ExitCode);  // 5장 종료 코드 처리
        return proc;
    }
}
```

## 7. Unity 6 측 예시 (C#)

```csharp
using System;
using System.Text;
using System.IO.Pipes;
using UnityEngine;

public sealed class LaunchArgs
{
    public int ArgsVersion; public string LauncherVersion, Mode, UserId, Nickname;
    public string GameVersion, PipeName, LobbyId, JoinCode;
    public int ProtocolVersion, MaxPlayers = 4;
    public bool Dev;

    public static LaunchArgs Parse(string[] argv)
    {
        string Get(string key)
        {
            var prefix = $"--{key}=";
            foreach (var a in argv)
                if (a.StartsWith(prefix, StringComparison.Ordinal)) return a.Substring(prefix.Length);
            return null;
        }
        var r = new LaunchArgs
        {
            Dev = Array.Exists(argv, a => a == "--gp-dev"),
            ArgsVersion = int.TryParse(Get("gp-args-version"), out var v) ? v : 0,
            LauncherVersion = Get("gp-launcher-version"),
            Mode = Get("gp-mode") ?? "solo",
            UserId = Get("gp-user-id"),
            GameVersion = Get("gp-game-version"),
            PipeName = Get("gp-ipc-pipe"),
            LobbyId = Get("gp-lobby-id"),
            JoinCode = Get("gp-join-code"),
            ProtocolVersion = int.TryParse(Get("gp-protocol-version"), out var p) ? p : 0,
        };
        var n = Get("gp-nickname");
        if (n != null) r.Nickname = Encoding.UTF8.GetString(Convert.FromBase64String(n));
        if (int.TryParse(Get("gp-max-players"), out var m)) r.MaxPlayers = m;
        return r;
    }
}

public static class Bootstrap
{
    [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.BeforeSceneLoad)]
    static void Init()
    {
        var args = LaunchArgs.Parse(Environment.GetCommandLineArgs());
        if (!args.Dev)
        {
            if (string.IsNullOrEmpty(args.PipeName)) { Application.Quit(21); return; }
            if (args.ArgsVersion != 1)               { Application.Quit(20); return; }
        }
        Session.Current = args;                    // 이후 Lobby/Relay 로직에서 사용
        // GP_ACCESS_TOKEN 은 Environment.GetEnvironmentVariable 로 읽기
    }
}
```

## 8. 참고 사항

- Lobby/Relay는 Supabase와 별개로 **Unity Authentication** 로그인이 필요하다. 익명 로그인 후 Lobby 플레이어 데이터에 `gp_user_id`를 넣어 Supabase 계정과 매핑하는 방식을 가정했다.
- Lobby 데이터(Public)에 `game_version`, `protocol_version`, `host_user_id`를 넣어 두면 참가 전 버전 비교가 가능하다.
- `invites.join_code`는 짧은 수명(기본 10분)이며 수신자/발신자만 조회할 수 있다.
