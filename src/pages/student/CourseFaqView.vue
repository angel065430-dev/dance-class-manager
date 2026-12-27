<template>
  <section class="mx-auto max-w-2xl space-y-6 text-sm leading-relaxed text-gray-700">
    <h1 class="text-xl font-bold text-gray-900">課程報名與上課須知</h1>

    <details class="space-y-3 rounded-lg border border-gray-200 p-4">
      <summary class="cursor-pointer text-base font-semibold text-gray-900">報名與付款</summary>
      <p>期課請到「課程資訊與報名」，展開班級後勾選報名，再依「我的報名」上的資訊完成付款。</p>
      <p>一般單堂在課前 36 小時開放，加開課可提早報名，皆於課前 90 分鐘截止，有空位即可報名。到場 LINE Pay 的場次，尚未付款且臨時無法出席，請在課前 90 分鐘以前到「我的報名 → 單堂報名」取消。已付款的單堂不提供退費。</p>
      <p>須課前付款的加開課，距開課至少 24 小時報名可選銀行轉帳或 LINE Pay，須在報名後 24 小時內付款並回報。距開課不足 24 小時且超過 3 小時報名可選銀行轉帳或課前 LINE Pay，須在報名後 60 分鐘內付款並回報。課前 3 小時起採到場 LINE Pay，課前 90 分鐘截止報名。預付訂單逾期未回報，名額將釋出。已回報者可在「我的報名」查看確認收款進度。</p>
    </details>

    <details class="space-y-3 rounded-lg border border-gray-200 p-4">
      <summary class="cursor-pointer text-base font-semibold text-gray-900">請假與補課</summary>
      <p>期課請假在原堂課前 2 小時截止。到「我的報名 → 請假」展開班級、選好日期，再按「確認請假」，成功後會釋出座位並取得補課點數。若想取消請假，須在同一截止時間前，且原堂仍有空位、該筆點數可全數收回。</p>
      <p>到「我的報名 → 補課」，展開班級選日期。補課與單堂共用空位，先到先得。預約成功會扣點，預約及取消皆在補課當堂課前 90 分鐘截止。截止前取消會退點並沿用原期限。逾時未取消且未出席，視同已補課，點數不退回。</p>
      <p><strong>補課點數效期：</strong>福和點數可在福和路教室跨班、跨期使用。效期為 36 天，自請假生效日起算。2027/1/6–1/12、2/3–2/10 不計入效期。取消 4/30 統一截止限制，實際效期以「我的報名 → 補課」顯示為準。</p>
      <p><strong>補課差額：</strong>福和場次有空位，且該堂有效點數剛好差 0.5 點時，可補 NT$150 預約。可匯款或用 LINE Pay，付款後請回「我的報名 → 補課」填寫匯款帳號末五碼或登記 LINE Pay 付款。</p>
      <p><strong>付款及回報期限：</strong>預約後 24 小時內，最晚須在開課前 90 分鐘完成，以較早時間為準。逾期未回報，系統會取消預約、釋出名額並退回點數。已回報待核帳的預約會保留。</p>
    </details>

    <details id="refunds" class="space-y-3 rounded-lg border border-gray-200 p-4">
      <summary class="cursor-pointer text-base font-semibold text-gray-900">期課退費</summary>
      <p class="font-medium">本節適用於本頁公布後新開放報名的期課。已報名的學員如需退費，請先私訊老師確認。</p>
      <p>請用 LINE 私訊老師，提供姓名及班級。以老師收到申請的時間為準，第一堂開課前申請退出，全額退還已繳的期課費用。</p>
      <p>開課後申請，退款按「整期實付金額 × 未使用堂數 ÷ 原報名總堂數」計算。原堂已上完且有出席，或未請假而缺席，視為已使用。例如整期 7 堂、實付 NT$2,000，剩 6 堂未使用時，約退 NT$1,714。</p>
      <p>已請假的原堂，若尚未預約補課、補課已取消，或已預約但補課日未到，視為未使用。已實際補課，或補課日已過且預約未取消，原先請假的那一堂視為已使用。同一原堂只計一次。</p>
      <p>辦理退費時，老師會一併處理使用這筆期課點數且日期未到的補課預約，並收回這筆期課尚未使用的點數。如有適用的法定退費規定，依該規定辦理。</p>
    </details>

    <details class="space-y-3 rounded-lg border border-gray-200 p-4">
      <summary class="cursor-pointer text-base font-semibold text-gray-900">福和教室門禁</summary>
      <p>有當堂上課資格的學員，課前 2 小時可登入「我的報名」，在自己已報名或已預約的當天場次點「查看教室密碼」。已請假的原堂不提供密碼查詢。</p>
      <p>課前 15 分鐘起可入場。一樓大門與 B1 玻璃門使用同一組密碼，輕觸門鎖面板後輸入即可。</p>
    </details>

    <details class="space-y-3 rounded-lg border border-gray-200 p-4">
      <summary class="cursor-pointer text-base font-semibold text-gray-900">福和教室等候與入場</summary>
      <p>若前一堂尚未結束，請在教室外安靜等候、放低音量，避免大聲聊天或嬉鬧。請等前一堂結束再進入教室準備上課，謝謝大家一起維護上課環境！</p>
      <p>教室只有一間廁所。如需換裝，請在允許入場的時段提早到，或先在家把上課服穿在外衣裡面。</p>
      <p class="font-semibold">教室沒有飲水機，請自備飲用水。</p>
    </details>

    <details class="space-y-3 rounded-lg border border-gray-200 p-4">
      <summary class="cursor-pointer text-base font-semibold text-gray-900">更改或忘記登入 PIN</summary>
      <p>登入後可到「我的帳號 → 更改 PIN」自行修改。忘記 PIN 時，請用 LINE 私訊老師，提供報名時的姓名或手機號碼。老師核對身分並協助重設後，請用重設的 PIN 登入，再到「我的帳號」改成自己的 6 位數 PIN。</p>
    </details>

    <RouterLink to="/courses" class="inline-block py-2 font-medium text-pink-700 underline">返回課程資訊與報名</RouterLink>
  </section>
</template>
