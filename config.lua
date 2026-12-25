Config = Config or {}

Config.CheckpointPileModel = `prop_offroad_tyres02`

Config.MinRacerNameLength = 4
Config.MaxRacerNameLength = 24

Config.MinimumCheckpoints = 2 -- Tối thiểu 2 checkpoint (xuất phát + đích)

Config.MinTireDistance = 2.0 
Config.MaxTireDistance = 15.0 

Config.MaxTrackNameLength = 50 

-- Phần thưởng item cho ba tay đua về đích đầu tiên.

Config.RaceRewards = {
    [1] = { item = 'lockpick', amount = 15 },
    [2] = { item = 'lockpick', amount = 10 },
    [3] = { item = 'lockpick', amount = 5 },
}
Config.RaceRegistrationSeconds = 60 -- Thời gian người chơi được nhấn O để đăng ký sau /start_racing


Config.OnlyInRace = true -- Chỉ hiển thị HUD khi đang tham gia cuộc đua
Config.ShowTitle = false -- Hiển thị tên đường đua phía trên HUD
Config.Left = '2.0vw'
Config.Bottom = '22.0vh' -- Nâng cao trên minimap (chỉnh số vh nếu muốn cao/thấp thêm)
Config.Scale = 1.0
Config.HideInPauseMenu = true
Config.UpdateMs = 200


Config.SoundEnabled = true
Config.SoundVolume = 0.55


Config.MaxRacers = 0 -- 0 = Không giới hạn số tay đua tham gia
Config.JoinSpawnIntervalMs = 80 -- Giãn cách mỗi lần tạo xe trong hàng đợi FIFO (ms)
Config.GridMaxSlots = 12 -- Tối đa số ô lưới trên mặt đường (đông hơn sẽ xếp chồng an toàn nhờ Ghost Mode)
Config.GridLateralOffset = 2.2 -- Khoảng cách ngang từ tâm đường ra 2 bên hàng trái/phải (m)
Config.GridRowSpacing = 6.5 -- Khoảng cách dọc giữa các hàng xe (m)
Config.GridStaggerOffset = 2.2 -- Độ so le của hàng phải so với hàng trái kiểu F1 (m)
Config.GhostDurationSeconds = 15 -- Số giây bật Ghost Mode (xuyên xe) sau khi xuất phát
Config.GhostCheckRadius = 35.0 -- Bán kính kiểm tra xe đua xung quanh để xuyên xe (m)
Config.GhostOtherAlpha = 165 -- Độ mờ của xe đối thủ khi đang bật Ghost Mode (0-255)
Config.GhostSelfAlpha = 220 -- Độ mờ nhẹ của xe bản thân khi đang bật Ghost Mode (0-255)
Config.LeaderboardMaxRows = 10 -- Số dòng tối đa gửi lên UI Hàng chờ / BXH (+ luôn kèm dòng bản thân)
Config.FinishGraceSeconds = 30 -- Đếm ngược kết thúc sau khi Top 1 về đích (0 = tắt)
Config.EnableGuidanceArrow = true -- Bật mũi tên 3D trên nóc xe chỉ hướng tới Checkpoint tiếp theo
Config.WrongWaySeconds = 2.0 -- Đi ngược hướng liên tục bao nhiêu giây mới bật cảnh báo
Config.ResetVehicleEnabled = true -- Bật tính năng giữ phím R hoặc lệnh /resetxe để cứu hộ xe về checkpoint gần nhất
Config.ResetVehicleHoldSeconds = 1.5 -- Thời gian nhấn giữ phím R để cứu hộ xe (giây)
Config.ResetVehicleCooldownSeconds = 8 -- Thời gian chờ giữa 2 lần cứu hộ xe (giây)
Config.ResetVehicleGhostSeconds = 3 -- Số giây bật Ghost Mode sau khi cứu hộ để tránh cản xe phía sau

