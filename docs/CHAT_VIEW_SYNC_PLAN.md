# Kế hoạch sửa luồng render ChatView

Đề xuất ngày 23/12/2026 · Chưa triển khai. Các tên API, event và trường dữ liệu mới dưới đây là đề xuất cho Rust và Flutter.

## 1. Hành vi cần đạt

| Tình huống | Dữ liệu dùng để render | Khi nào được thao tác |
| --- | --- | --- |
| Mở A có ID, kể cả tự chọn lúc khởi động | Vào `conversation:{rootId}`, lấy trang cuối và trạng thái hiện tại. Cuộn lên lấy thêm từng trang 50 bước | Sau khi vào đúng room, đồng bộ xong và Socket.IO còn live |
| Đang xem A, mất mạng hoặc app vào nền | Giữ nội dung, nháp, ảnh và vị trí đọc. Khi kết nối lại hoặc tiếp tục app, lấy phần thay đổi từ mốc đã áp dụng của A | Khóa ngay khi mất kết nối hoặc cần đối soát. Mở lại sau khi bắt kịp |
| Đang đồng bộ A, bấm B | Rời A, mở trang cuối B. Phản hồi muộn của A không được thay đổi B | Theo trạng thái của B |
| Tạo chat mới | Rời room cũ. ChatView chưa đăng ký bất kỳ luồng dữ liệu conversation nào | Cho soạn và gửi tin đầu khi kết nối ứng dụng live. Khóa ngay khi gửi |
| Tin đầu có ID chính thức | Vào room theo ID server trả, lấy trang cuối cùng trạng thái lượt hiện hành, kể cả khi AI đã trả lời xong | Sau khi đồng bộ như lúc mở A |

**Phạm vi khóa đề xuất.** Khóa ô nhập và mọi hành động trong chat khi đang tải, kể cả tải thêm lịch sử. Vẫn cho đọc, cuộn nội dung đã có, chuyển conversation, thoát và thử lại đồng bộ. Kết nối Socket.IO của ứng dụng vẫn phục vụ sidebar và báo tình trạng mạng khi mở chat trắng. ChatView chỉ dùng trạng thái kết nối lúc này.

## 2. Những điểm phải sửa trong mã hiện tại

| Vị trí | Phát hiện và ảnh hưởng |
| --- | --- |
| [socket/mod.rs](../server/src/socket/mod.rs), [chat/state.rs](../server/src/chat/state.rs), [session_watch.rs](../server/src/session_watch.rs) | Room `conv:<id>` đang phục vụ `fileschange`. `session:update`, `chat:stream` và `streams:update` vẫn phát chung. `fileschange` còn có thể mang cả session. Chỉ đổi tên room sẽ vẫn truyền nội dung thừa. |
| [dashboard_screen.dart](../lib/features/dashboard/presentation/dashboard_screen.dart), [session_repository_impl.dart](../lib/features/sessions/data/session_repository_impl.dart) | Khi reconnect, `_resyncSelectedConversation` gọi `_loadFullSessionDetail`. Dashboard và repository cùng yêu cầu đồng bộ danh sách. Danh sách, chi tiết và stream có thể ghi đè nhau. |
| [step_merge.dart](../lib/features/sessions/domain/step_merge.dart), [thread.rs](../server/src/chat/thread.rs) | agy có thể lặp hoặc lùi `stepIndex`. Các thành viên có chỉ số riêng và có thể trùng thời gian. Khi trùng khóa, `mergeNewerSteps` chỉ cập nhật bước cuối. Kết quả tool đến muộn có thể sửa bước ở giữa. |
| [chat_canvas_view.dart](../lib/features/chat/presentation/chat_canvas_view.dart) | Cache nhóm tin phụ thuộc nhiều vào số bước, bước đầu/cuối và số file. Sửa một bước giữa hoặc thay nội dung cùng độ dài có thể không làm mới giao diện. |
| [start.rs](../server/src/chat/start.rs), [store.rs](../server/src/infra/store.rs), [outgoing_message.dart](../lib/features/chat/domain/outgoing_message.dart) | Đã có `clientMessageId` và bảng `chat_client_messages` giữ khóa 7 ngày. Khi ghi DB lỗi vẫn cho gửi. Một nhánh đợi ID 4 giây có thể trả `ok: true` với ID rỗng. Dashboard còn đoán ID qua prompt trên stream chung. Hai chat cùng nội dung dễ bị gắn nhầm. |

## 3. Một nguồn dữ liệu cho từng ChatView

1. **Server xác định room.** Chuẩn hóa ID qua quan hệ giao việc, chuỗi thành viên và liên kết máy phụ về conversation gốc đang hiển thị. Kiểm tra quyền đọc trước khi join, lấy trang hoặc truy vấn kết quả gửi. Mọi đường phát dùng cùng hàm xác định đích. Chặn vòng lặp và loại trùng khi nhiều đường cùng trỏ về một gốc.
2. **Cha nhận đúng phần của con.** Bước của thành viên chuỗi được hợp nhất theo thứ tự hiển thị. Tiến trình PM, lane, file và tool của subagent gắn `memberId`, `taskId` hoặc `laneId` vào dữ liệu cha. Giữ riêng stream trả lời của cha. Không nhân đôi bong bóng hay tạo mục sidebar cho con ẩn.
3. **Tách sidebar.** Kênh chung chỉ mang danh sách tóm tắt, thay đổi tiêu đề, trạng thái chạy, thời điểm, số file và xóa. Gỡ phụ thuộc của ChatView vào `streams:update`, `request-streams`, `session:update`, `chat:stream` chung và các bản sao `bridge:*`. Không để dữ liệu tóm tắt ghi vào kho chi tiết hoặc tự đổi lựa chọn.
4. **Một nơi quản lý đăng ký.** Tạo `ConversationSyncController` trong Flutter. Dashboard chuyển lựa chọn cho controller, ChatCanvasView chỉ đọc trạng thái của lựa chọn đó. Dùng lại SocketGateway. Đổi chat, đổi server, disconnect hoặc dispose làm mất hiệu lực yêu cầu cũ, hủy listener và đợt gộp stream đang chờ. Gắn mỗi lần mở với một số thứ tự, kể cả A → B → A. Server tuần tự hóa đổi room trên cùng socket để yêu cầu join muộn không để lại room thừa.
5. **Rà các bên đang dùng event chung.** Chuyển [bridge](../server/src/bridge/mod.rs), [delegation](../server/src/delegation/mod.rs), Agent map, chi tiết subagent, PM, lịch, retry, quyền và câu hỏi sang cùng nguồn dữ liệu theo root. Với bridge, máy chính phải đăng ký đúng room bên máy phụ, đăng ký lại khi cầu nối phục hồi và bù dữ liệu còn thiếu. Phân biệt ID trùng giữa hai máy. Màn phụ cùng xem một root dùng chung đăng ký và chỉ rời khi người xem cuối đóng.

## 4. Giao thức mở và đồng bộ bù

| Thao tác đề xuất | Hợp đồng |
| --- | --- |
| Socket `conversation:watch` | Gửi `conversationId, viewId, cursor?`. Server join trước khi chốt mốc dữ liệu. ACK trả `rootId, viewId, mode, throughCursor, syncId`. |
| GET `/api/conversation/sync` | Gửi `syncId, pageToken?`. Chế độ `latest` trả trang cuối. Chế độ `delta` trả các thay đổi sau cursor đến hết `throughCursor`. Mỗi trang có `nextPageToken` và `hasMore`. Trang cuối kèm trạng thái tại mốc đã chốt. |
| Socket `conversation:update` | Chỉ phát vào `conversation:{rootId}`. Gói thay đổi mang `rootId, fromCursor, toCursor, upserts, removedStepIds` và các thay đổi trạng thái liên quan. |
| Socket `conversation:stream` | Bản stream tích lũy có `rootId, turnId, streamSeq`. Giữ cơ chế gộp token. Khi kết thúc phải chốt trạng thái và bước đã ghi, loại gói cũ đến trễ. |
| Socket `conversation:unwatch` | Rời đúng đăng ký khi đổi hoặc đóng chat. Không để lệnh rời cũ hủy đăng ký mới. |

### Mốc đồng bộ và thứ tự xử lý

- Server cấp `stepId` ổn định theo thành viên và bản ghi nguồn, giữ nguyên khi nội dung thay đổi. Dùng khóa sắp xếp xác định khi thời gian bằng nhau. Cùng ID áp dụng cho trang cuối, trang cũ, delta và widget. Phân biệt **định danh bước** với **thứ tự thay đổi**.
- Đề xuất lưu trong SQLite số phiên bản tăng dần theo root và chỉ mục thay đổi theo phiên bản, gồm ID bước thêm, sửa, xóa và tham chiếu dữ liệu nguồn. Ghi thay đổi và tăng phiên bản trong cùng giao dịch trước khi phát. Dùng chỉ mục transcript hiện có của agy, Claude và Codex, bổ sung đọc tiến theo từng nguồn. Phải ghi nhận cả thay đổi khi không có người xem, kể cả khoảng mất mạng dài hơn cửa sổ snapshot. Không lưu từng token. Công việc đọc đĩa nặng chạy trong `spawn_blocking`.
- Cursor do server cấp, gắn với root, thế hệ dữ liệu và phiên bản. Chỉ tiến cursor khi đã áp dụng trọn phần dữ liệu tương ứng. Server giữ kết quả phân trang nhất quán đến mốc đã chốt trong thời hạn của `syncId`. Nếu phiên tải hết hạn thì tiếp tục từ mốc đã áp dụng an toàn. Không dùng `stepIndex + 1`, số phần tử hoặc thời gian làm mốc duy nhất.
- Client gắn listener trước khi watch, tạm giữ event đến trong lúc chờ ACK và tải trang. Gộp theo `stepId` ở mọi vị trí, áp dụng xóa tường minh, giữ phần lịch sử đã tải. Bỏ gói trùng, chỉ áp dụng gói nối tiếp. Khi thiếu phiên bản, bộ đệm đầy hoặc rớt mạng lần nữa, yêu cầu bù từ mốc liên tục cuối cùng. Chỉ chạy một lần đồng bộ cho mỗi lựa chọn.
- Chốt bằng ACK kiểm tra phiên bản hiện tại của root sau khi xử lý bộ đệm. Còn thiếu thì lấy tiếp. Đối soát stream, lane, file, lịch, retry, câu hỏi, quyền và plan kể cả khi **không có step mới**. Dùng phiên bản trạng thái để ngăn phản hồi GET cũ ghi đè event mới hơn. Không đợi AI kết thúc mới cho thao tác.
- Khi server restart, dùng lại cursor bền và khôi phục trạng thái lượt. Nếu nhật ký đã dọn, ưu tiên bù theo mốc nguồn còn xác thực được. Chỉ khi dữ liệu bị viết lại hoặc không còn mốc đáng tin mới trả `resetRequired` kèm lý do và nạp lại **trang cuối**. Nếu bị xóa hoặc mất quyền, đóng đăng ký và hiện thông báo. Không tự tải toàn bộ transcript.

**Ví dụ nghiệm thu.** A đã áp dụng đến phiên bản 120. Khi nối lại, server chốt 245, trong lúc tải có thêm 246 và 247. App nhận đủ thay đổi 121–245 qua các trang rồi áp dụng 246–247 đúng một lần. Nếu nhận 247 trước 246, giữ khóa và bù phần thiếu. Bước có sẵn bị sửa ở phiên bản 180 phải thay ngay tại chỗ.

## 5. Vòng đời widget gửi tin và chống gửi lặp

### Quy tắc hiển thị cho mọi tin, kể cả tin đầu và lần thử lại

| Tình huống | ChatView hiển thị |
| --- | --- |
| Vừa bấm gửi | Hiện widget tạm “Đang gửi…” và chặn bấm đúp ngay trong khung hình đầu. |
| Server xác nhận đã nhận tin, kể cả steer hoặc follow-up | **Xóa ngay widget tạm khỏi danh sách và cache render**, giải phóng nội dung và ảnh của lần gửi đó. Không giữ chỗ, không hiện “Đã gửi”, không đợi socket mới xóa. |
| Socket trả bước người dùng thật | Render từ dữ liệu `conversation:update` của đúng room, mỗi `stepId` chỉ xuất hiện một lần. Phản hồi gửi không tự tạo bong bóng lịch sử. |
| Server xác nhận gửi thất bại | Chỉ trường hợp này giữ widget lỗi cùng nội dung, ảnh và nút “Thử lại”. Dùng lại `clientMessageId`. Khi thử lại thành công, xóa widget ngay. |
| Timeout hoặc mất phản hồi, chưa biết kết quả | Gỡ widget tạm, hiện “Đang kiểm tra trạng thái gửi…” ở thanh trạng thái. Giữ dữ liệu cần đối soát ngoài danh sách chat. Chỉ hiện lại widget lỗi khi xác nhận gửi thất bại. |

- Nếu socket đến trước phản hồi gửi, dùng `clientMessageId` đính kèm bước thật để gỡ widget tạm và render bước thật trong cùng một lần cập nhật. Phản hồi muộn không tạo lại widget hay xóa bước thật.
- Nếu tin đầu đã được nhận nhưng chưa có ID room, gỡ widget ngay và chỉ hiện trạng thái chờ ID trên thanh chat. Khi vào room muộn hoặc lỡ event do mất mạng, lấy bước thật qua trang cuối hoặc đồng bộ bù theo mục 4. Nếu steer không sinh bước người dùng, không tự dựng bong bóng thay thế.
- Sửa `_settleOutgoing` và `visibleOutgoing` để bỏ nhánh giữ `OutgoingStatus.sent` trong 10 phút, bỏ so khớp nội dung và `baselineCount` để quyết định ẩn tin. Giữ khóa chống trùng độc lập với vòng đời widget.

### Xác nhận gửi và chọn room

1. Tạo `draftId` riêng mỗi lần mở chat mới, thay khóa chung `pending_optimistic`. Mỗi ý định gửi tạo đúng một `clientMessageId` trước lần chờ bất đồng bộ đầu tiên. Nút gửi, Enter, phím tắt và thao tác thử lại đi qua một hàm kiểm tra. Hai tin chủ động gửi cùng nội dung có hai mã khác nhau.
2. Giữ `POST /api/chat/send` cho tin đầu. Lưu mã đang chờ theo máy chủ và bản nháp bằng kho trạng thái ứng dụng để có thể đối soát sau khi app khởi động lại. Giữ nháp và ảnh đến khi biết kết quả. Bong bóng “Đang gửi…” chỉ là phản hồi giao diện.
3. Dùng lại bảng hiện có. Trước khi chạy provider, server đăng ký mã duy nhất một cách nguyên tử, gắn người gửi, đích và dấu nhận biết nội dung. Cùng mã, cùng yêu cầu trả trạng thái hoặc kết quả cũ gồm `conversationId, rootId, source, delivery`. Cùng mã khác yêu cầu trả lỗi xung đột. Nếu không ghi được khóa thì báo lỗi trước khi khởi chạy. Áp dụng chung cho HTTP, Socket.IO, bridge, steer và follow-up, giữ riêng retry nội bộ của provider.
4. Khi chưa có ID, trả `pending`. Cập nhật liên kết mã với ID ngay khi provider báo ID, kể cả sau timeout của HTTP, tại [TurnCtx::register](../server/src/chat/turn.rs) và các đường khởi chạy tương ứng. Thêm GET `/api/chat/message-status?clientMessageId=…` có thể chờ kết quả một lần với thời hạn rõ ràng. Gọi khi pending, mất phản hồi, reconnect, mở lại app hoặc bấm “Kiểm tra lại”. Không polling, không nghe stream để đoán ID theo prompt.
5. Nếu server chết giữa lúc chạy provider và lúc ghi kết quả, đối chiếu lượt đang chạy và lịch sử theo mã. Nếu chưa thể xác định, báo “Chưa xác định được trạng thái gửi” và cho kiểm tra lại. Không tự chạy lần hai hoặc sinh khóa mới. Chỉ thử gửi lại cùng mã khi còn hiệu lực và server xác nhận an toàn. Phân biệt mất ACK với lỗi chắc chắn trước khi chạy.
6. Khi tin đầu có đúng mã và ID, mở conversation thật, watch và lấy trang cuối. Nếu người dùng đã chuyển màn, cập nhật kết quả nền cho đúng bản nháp và sidebar. Không chuyển widget tạm sang room mới. Bỏ `matchesPendingNewConversation` khỏi quyết định chọn room.

## 6. Khóa thao tác và render

- **Điều kiện mở chat có ID** gồm socket live, đúng máy và room đã ACK, đã theo kịp mốc server xác nhận, không có khoảng thiếu, đã nhận trạng thái tương tác và không đang tải. HTTP trả 200 hoặc có mạng trở lại chưa đủ để mở. Sau đó vẫn áp dụng giới hạn hiện có của lịch, retry và máy phụ. Chat trắng dùng điều kiện riêng ở mục 1.
- Dùng một điều kiện chung cho widget lẫn hàm thực thi. Chặn nhập, gửi, dán, ảnh, chọn model/agent, dừng, hẹn/hủy, retry, phản hồi quyền, câu hỏi, duyệt plan và hành động trong menu đã mở. Kiểm tra lại ngay trước khi gửi lệnh sau mỗi hộp nhập hoặc chọn file. Không để callback cũ tác động lên chat mới.
- Hiển thị ngay tại `composer-blocked` các nhãn “Đang tải hội thoại…”, “Mất kết nối”, “Đang đồng bộ tin mới…”, “Đang xác nhận tin đầu…”. Sau lỗi hoặc timeout, tắt spinner và hiện nguyên nhân cùng nút “Thử lại”. Lỗi tải lịch sử cũ chỉ kết thúc lần tải đó, cho dùng lại chat nếu phần mới nhất vẫn đồng bộ. Sau mỗi thao tác thay đổi dữ liệu, GET đối soát đúng conversation, kể cả khi lỗi.
- Dùng `AnimatedSwitcher` và `AnimatedSize` tại chỗ, `reduceMotionOf`, spinner tiết kiệm tài nguyên, màu ngữ nghĩa và nền đục khi tương phản cao. Không tự mở hộp thoại. Giữ nguyên nháp, ảnh, nhóm đang mở và điểm đọc. Với danh sách đảo, chỉ bám đáy khi cách đáy dưới 120 px và không đang tải lịch sử. Khi đọc phía trên, báo có tin mới.
- Cập nhật cache theo phiên bản dữ liệu render của từng lượt và ID ổn định. Bước giữa, file, lane hay trạng thái đổi đều phải làm mới đúng nhóm liên quan. Tách stream đang chạy để mỗi đợt token không dựng lại toàn bộ lịch sử. Trang cũ về muộn không được ghi đè phiên bản mới hoặc khôi phục bước đã xóa.

## 7. Thứ tự triển khai

| Đợt | Công việc | Điều kiện qua bước |
| --- | --- | --- |
| 1 | Viết test tái hiện, thống nhất DTO camelCase, khóa gửi và API tra cứu. Cập nhật Rust, model và repository Flutter cùng đợt | Bấm đúp, mất phản hồi hoặc ID đến trễ chỉ tạo một lượt |
| 2 | Xây chỉ mục thay đổi, đọc delta nhiều trang, chuẩn hóa root, API watch/sync và trạng thái. Đo số byte, thời gian và dung lượng chỉ mục | Kết quả sau đồng bộ khớp dữ liệu server, kể cả vượt cửa sổ snapshot |
| 3 | Chuyển Flutter sang controller, tách dữ liệu sidebar, xử lý nháp, khóa thao tác, cache và cuộn | Mọi chuyển trạng thái có widget test trên desktop và mobile |
| 4 | Chuyển bridge, PM, Agent map và màn phụ. Ngừng phát chi tiết chung, dọn listener cũ, cập nhật API và AGENTS.md | Kiểm tra hai máy chỉ nhận chi tiết room đã đăng ký, sidebar vẫn cập nhật |
| 5 | Kiểm thử tích hợp, đo lưu lượng khi reconnect, chạy phân tích và build theo quy trình dự án | Đạt toàn bộ ca bên dưới |

Khi chuyển phiên bản, phân biệt client hỗ trợ giao thức mới ngay lúc kết nối. Nếu cần giữ tương thích tạm thời, cô lập client cũ trong room riêng. Client mới không nhận song song hai nguồn chi tiết. Nếu server chưa hỗ trợ giao thức, báo cần cập nhật và giữ chat ở chế độ đọc.

### Kiểm thử bắt buộc khi triển khai

- [x] Hai client xem A và B, rồi cùng xem A. Chỉ client đúng room nhận nội dung. Đóng một client không ảnh hưởng client còn lại. Chuyển sang chat trắng nhận **0** sự kiện chi tiết. _Đạt 2026-12-23: `server/scripts/test_conversation_sync.py` ca `rooms`, `stream`, `interactions`, `switch`, `oldclient` trên server cô lập (AGENTS.md mục 8.28)._
- [ ] Mất mạng khi không có bước mới, giữa stream, sau khi AI kết thúc, khi có hơn 500 bước mới, giữa hai trang bù. Với cursor hợp lệ, **0** lần tải lại chi tiết hoặc trang cuối. Thử mất mạng liên tiếp, restart server, proxy và app resume. _Đạt một phần (chưa tick): không có bước mới, restart `kill -9`, cursor sai/khác thế hệ, 105 bước qua 2 trang, thứ tự gói và gói trùng — ca `delta`, `chain`, `multipage`, `restart`. Chưa đo: giữa stream, hơn 500 bước, proxy, app resume._
- [ ] Bước trùng hoặc lùi chỉ số, trùng thời gian giữa thành viên, tool sửa bước cũ, nội dung đổi cùng độ dài, xóa bước, transcript viết lại. So sánh ID, nội dung, trạng thái và thứ tự với kết quả chuẩn phía server. _Chưa kiểm thử ở T9b._
- [ ] PM nhiều tầng, chuỗi đổi provider và máy phụ mất kết nối. Cha cập nhật đúng lane và file, không lộ chat con. Kiểm tra câu hỏi, duyệt plan và lịch đổi từ thiết bị khác khi offline. _Chưa kiểm thử ở T9b; chế độ cô lập tắt Bridge nên chưa có ca hai máy thật._
- [ ] Bấm gửi và Enter cùng khung hình, mất ACK sau khi provider đã chạy, hai bản nháp giống hệt, tin chỉ có ảnh, ID đến sau 4 giây, DB lỗi, gửi lại cùng khóa sau restart, khóa hết hạn. Đếm số lượt provider thực sự khởi chạy. _Đạt một phần (chưa tick): 3 yêu cầu song song cùng mã = 1 lượt, mất ACK, hai bản nháp giống hệt = 2 lượt, xung đột mã — ca `first`, `lostack`, `failedsend`. Chưa đo: tin chỉ có ảnh, ID đến sau 4 giây, DB lỗi, gửi lại sau restart, khóa hết hạn._
- [ ] Widget test cho tin đầu, tin tiếp và retry. Khi xác nhận thành công trước socket, khung hình kế tiếp có **0 widget tạm** dù socket còn chậm. Khi socket đến trước, chỉ thấy **1 bước thật**. Kiểm tra cả event lặp, mất event, steer không sinh bước, follow-up chờ lâu và hai tin giống nhau. _Ngoài phạm vi T9b (đã có `test/chat_view_integration_test.dart`, `chat_send_status_test.dart`)._
- [ ] Gửi thất bại giữ đúng nội dung và ảnh để thử lại. Mất ACK chưa rõ kết quả chỉ cho kiểm tra trạng thái. Retry thành công xóa widget lỗi ngay, không để cache hoặc phản hồi muộn dựng lại. _Phía server đạt (`failedsend`: `failed` + `retryable`, không chạy provider); phần widget chưa kiểm ở T9b._
- [ ] A → B → A khi ACK, GET và stream cũ còn chờ. Tải trang cũ trùng lúc nhận tin mới. Giữ vị trí đọc, không nhân listener, không kẹt spinner, không có lệnh chat lọt qua lúc khóa. _Đạt một phần (chưa tick): socket cấp giao thức (ca `switch`) và controller với payload thật (`test/conversation_protocol_test.dart`). Chưa đo: GET/stream cũ còn chờ, trang cũ trùng lúc có tin mới, giữ vị trí đọc._
- [ ] Mở rộng các test `step_merge`, `pending_new_conversation`, `outgoing_message`, `chat_detail_loading`, `chat_scroll_pagination`, `composer_blocked`, `composer_busy` và thêm test controller, Socket.IO và SQLite.
- [ ] Chạy `cargo fmt --check`, `cargo check`, `cargo test` trong server, `flutter analyze`, `flutter test`. Khi đã sửa code hai phía, chạy `make build-server`, `make restart-daemon`, xác nhận cổng 8787 phản hồi và `make build-linux`. Không build APK hoặc IPA trong phạm vi này.
