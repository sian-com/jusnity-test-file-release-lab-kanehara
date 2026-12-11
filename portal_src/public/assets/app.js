// 教材用：サンプル問題の一覧を API から読んで表示する
(function () {
  var list = document.getElementById("questions");
  fetch("/api/questions")
    .then(function (r) { return r.json(); })
    .then(function (d) {
      list.textContent = "";
      (d.items || []).forEach(function (q) {
        var li = document.createElement("li");
        li.textContent = q.question_id + " " + q.title;
        list.appendChild(li);
      });
    })
    .catch(function () { list.textContent = "読み込めませんでした"; });
})();
