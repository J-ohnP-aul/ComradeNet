(function () {
  'use strict';

  var form = document.getElementById('connectForm');
  if (form) {
    var input = document.getElementById('key1');
    var error = document.getElementById('formError');
    var button = document.getElementById('submitBtn');
    var connectingText = form.getAttribute('data-connecting') || 'Checking...';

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
  }

  // Success page: close the portal window, so the guest sees it vanish.
  // The button is the fallback for browsers that block a script close.
  var closer = document.getElementById('closeBtn');
  if (closer) {
    closer.addEventListener('click', function () {
      window.close();
    });
  }

  if (document.body.hasAttribute('data-autoclose')) {
    window.setTimeout(function () {
      window.close();
    }, 1500);
  }
})();
