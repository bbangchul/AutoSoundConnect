# AutoSoundConnect

Sony WH-1000XM5를 Mac과 iPhone에 동시에 연결해 쓰는 사람을 위한 실험용 macOS 메뉴 막대 앱입니다. Mac 입력과 오디오 출력 활동을 보고 기본 출력을 XM5 또는 내장 스피커로 전환합니다.

**‘iPhone에 양보’는 Mac 기본 출력을 내장 스피커로 옮기는 동작입니다.** iPhone의 유튜브나 음악 앱에서 ▶︎를 눌렀을 때 Mac 플레이어까지 멈추는 동작은 보장하지 않습니다. 실제로 어느 기기의 소리가 들리는지는 헤드셋의 멀티포인트 재생 우선순위에도 영향을 받습니다. [Sony 멀티포인트 가이드](https://helpguide.sony.net/mdr/wh1000xm5/v1/en/contents/TP1000541784.html)

## 시작하기

macOS 14.2 이상과 Swift 컴파일러가 포함된 Xcode Command Line Tools가 필요합니다.

1. Mac과 iPhone을 각각 XM5와 페어링합니다. iPhone의 **Sony | Sound Connect → All device settings → Connection → Connect to 2 devices simultaneously**를 켜고, 재연결 안내가 나오면 확인합니다.
2. 저장소를 내려받은 폴더에서 앱을 빌드하고 실행합니다.

   ```sh
   sh build-menu.sh
   open build/AutoSoundConnect.app
   ```

3. Mac 메뉴 막대의 헤드폰 아이콘을 누릅니다. 현재 출력과 최근 동작 이유를 확인하고 모드를 선택할 수 있습니다. **로그인 시 실행**은 같은 메뉴에서 설정합니다.

## 전환 규칙

| 모드 | 동작 |
| --- | --- |
| 자동 전환 | 내장 출력에서 오디오가 재생되고 최근 15초 이내에 Mac 입력이 있으면 XM5를 선택합니다. XM5에서 출력 활동이 멈추고 입력이 30초 이상 없으면 내장 스피커로 양보합니다. |
| Mac으로 전환 | 기본 출력을 XM5로 지정하고 수동 모드를 유지합니다. |
| iPhone에 양보 | 기본 출력을 내장 스피커로 지정하고 수동 모드를 유지합니다. |
| 자동 전환 중지 | 현재 출력을 유지합니다. 자동 모드를 다시 선택하면 감시를 재개합니다. |

자동 모드는 조건이 3초 동안 유지된 뒤 전환하며, 전환 시도 후 10초간 기다립니다. Core Audio 알림과 조건별 타이머를 사용합니다. 마이크나 통화 앱의 오디오 사용이 의심되면 자동 동작을 보류합니다.

## 선택 기능 — iPhone 단축어

시스템 재생 명령을 받는 플레이어를 대상으로, iPhone에서 들을 기기를 직접 선택하는 기능입니다. iPhone에서 Mac의 로컬 네트워크 주소에 접근할 수 있어야 합니다.

1. Mac에서 `python3 build-shortcuts.py`를 실행해 서명된 단축어 두 개를 생성합니다.
2. Mac의 단축어 앱에 `build/XM5 Mac 재생 제어.shortcut`을 추가합니다.
3. Mac 메뉴의 **이 기기에서 듣기 → iPhone 단축어 연결**을 켜고 **단축어 연결 주소 복사**를 누릅니다.
4. iPhone의 단축어 앱에 `XM5 이 기기에서 듣기.shortcut`을 추가하고 설정 질문에 복사한 주소를 붙여넣습니다. 연결 주소에는 이 Mac을 제어하는 페어링 키가 포함되므로 개인적으로 보관하세요.

iPhone에서 단축어를 실행해 **Mac에서 듣기** 또는 **iPhone에서 듣기**를 선택합니다. Mac의 Apple Music에서 재생·일시정지 명령이 반영되는 것을 확인했습니다. 플레이어가 일시정지한 뒤에도 Mac 출력 활동이 남으면 앱이 양보를 보류할 수 있습니다. 모든 플레이어의 양방향 청취 전환은 미검증 상태입니다.

## 직접 검증하기

```sh
swift AudioProbe.swift list          # 출력 이름·UID·기본 출력·프로세스 I/O
swift AudioProbe.swift activity 60   # 60초간 입력 유휴 시간과 화면·세션 이벤트 관찰
python3 listening_trial.py          # XM5 착용 후 실제로 들린 순간을 직접 표시
```

청취 도구에는 Python 3와 Tkinter가 필요합니다. 전환 시간에는 버튼을 누르는 사람의 반응 시간이 포함됩니다. 반복 시험용 [manual_matrix.py](manual_matrix.py)는 Mac 출력 변경을 따로 기록합니다. 두 도구가 만든 `logs/`에는 장치 식별자가 들어갈 수 있으며 Git에서 제외됩니다.
