using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace OpenUU.Views;

using OpenUU.Client;
using OpenUU.Shared;

public sealed class DevicePasswordPromptDialog : Window
{
    private readonly PasswordBox _passwordBox;
    private readonly System.Windows.Controls.CheckBox _saveCheckBox;

    public string ResultPassword => _passwordBox.Password.Trim();
    public bool ResultSavePassword => _saveCheckBox.IsChecked == true;

    public DevicePasswordPromptDialog(ManagedRemoteDevice device)
    {
        Title = L10n.T("client.pw_prompt_title");
        Width = 420;
        SizeToContent = SizeToContent.Height;
        ResizeMode = ResizeMode.NoResize;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        ShowInTaskbar = false;
        SetResourceReference(BackgroundProperty, "AppWindowBg");

        var root = new StackPanel
        {
            Margin = new Thickness(22, 20, 22, 20)
        };

        var titleText = new TextBlock
        {
            Text = L10n.T("client.pw_prompt_title"),
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
            Margin = new Thickness(0, 0, 0, 4)
        };
        titleText.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimary");
        root.Children.Add(titleText);

        var targetText = new TextBlock
        {
            Text = DeviceCodeFormatter.FormatInput(device.Target),
            FontSize = 11.5,
            FontFamily = new System.Windows.Media.FontFamily("Consolas"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            Margin = new Thickness(0, 0, 0, 10)
        };
        targetText.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondary");
        root.Children.Add(targetText);

        var descText = new TextBlock
        {
            Text = L10n.F("client.pw_prompt_desc", device.Alias),
            FontSize = 12.5,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 0, 0, 12)
        };
        descText.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondary");
        root.Children.Add(descText);

        _passwordBox = new PasswordBox
        {
            Height = 36,
            Padding = new Thickness(10, 7, 10, 7),
            FontSize = 13,
            VerticalContentAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 0, 10)
        };
        _passwordBox.SetResourceReference(System.Windows.Controls.Control.BackgroundProperty, "CardBg");
        _passwordBox.SetResourceReference(System.Windows.Controls.Control.ForegroundProperty, "TextPrimary");
        _passwordBox.SetResourceReference(System.Windows.Controls.Control.BorderBrushProperty, "ControlBorder");
        _passwordBox.KeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter)
            {
                e.Handled = true;
                DialogResult = true;
            }
        };
        root.Children.Add(_passwordBox);

        _saveCheckBox = new System.Windows.Controls.CheckBox
        {
            Content = L10n.T("client.pw_prompt_save"),
            IsChecked = false,
            FontSize = 12,
            Margin = new Thickness(0, 0, 0, 16)
        };
        _saveCheckBox.SetResourceReference(System.Windows.Controls.Control.ForegroundProperty, "TextSecondary");
        root.Children.Add(_saveCheckBox);

        var btnRow = new StackPanel
        {
            Orientation = System.Windows.Controls.Orientation.Horizontal,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right
        };

        var cancelBtn = new System.Windows.Controls.Button
        {
            Content = L10n.T("client.pw_prompt_cancel"),
            Padding = new Thickness(14, 7, 14, 7),
            Margin = new Thickness(0, 0, 8, 0),
            IsCancel = true,
            Style = (Style)System.Windows.Application.Current.FindResource("SecondaryButtonStyle")
        };

        var connectBtn = new System.Windows.Controls.Button
        {
            Content = L10n.T("client.pw_prompt_connect"),
            Padding = new Thickness(16, 7, 16, 7),
            IsDefault = true,
            Style = (Style)System.Windows.Application.Current.FindResource("PrimaryButtonStyle")
        };
        connectBtn.Click += (_, _) => DialogResult = true;

        btnRow.Children.Add(cancelBtn);
        btnRow.Children.Add(connectBtn);
        root.Children.Add(btnRow);

        Content = root;
        Loaded += (_, _) => _passwordBox.Focus();
    }
}
