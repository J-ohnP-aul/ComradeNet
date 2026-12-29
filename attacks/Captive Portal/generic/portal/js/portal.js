(function () {
  'use strict';

  var form = document.getElementById('connectForm');
  if (!form) { return; }

  var input = document.getElementById('key1');
  var toggle = document.getElementById('togglePw');
  var error = document.getElementById('formError');
  var button = document.getElementById('submitBtn');
  var connectingText = form.getAttribute('data-connecting') || 'Connecting...';

  if (toggle) {
    toggle.addEventListener('click', function () {
      var show = input.type === 'password';
      input.type = show ? 'text' : 'password';
      toggle.setAttribute('aria-label', show ? toggle.getAttribute('data-hide') : toggle.getAttribute('data-show'));
      input.focus();
    });
  }

  input.addEventListener('input', function () {
    if (input.value.trim().length) {
      error.hidden = true;
      input.classList.remove('invalid');
    }
  });

  form.addEventListener('submit', function (event) {
    if (!input.value.trim().length) {
      event.preventDefault();
      error.hidden = false;
      input.classList.add('invalid');
      input.focus();
      return;
    }
    button.disabled = true;
    button.textContent = connectingText;
  });
})();
